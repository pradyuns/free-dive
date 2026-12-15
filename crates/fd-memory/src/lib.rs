//! Bounded session memory buffers for already-redacted frames and action summaries.
//!
//! Every tier is count- and byte-bounded. Memory is scoped to one session and one privacy
//! policy generation: recalls from another session or generation are refused, and a policy
//! change purges every frame captured under the old one. Compaction runs as an owned job off
//! the hot path and keeps only redacted history, so a provider rollover restores the goal and
//! what happened without secrets, approval nonces or replayable tool calls.

use fd_protocol::driver::CaptureFramePacket;
use serde::{Deserialize, Serialize};
use std::collections::{HashMap, VecDeque};
use thiserror::Error;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Error)]
pub enum ContextError {
    #[error("request is outside the active session")]
    OutOfSession,
    #[error("request uses a different privacy policy generation or an outdated summary")]
    Stale,
    #[error("keyframe not found")]
    NotFound,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct WarmLedgerEntry {
    pub elapsed_ms: u64,
    pub app_name: String,
    pub action_summary: String,
    pub user_utterance: Option<String>,
}

impl WarmLedgerEntry {
    pub fn format_compact(&self) -> String {
        let total_secs = self.elapsed_ms / 1000;
        let mins = total_secs / 60;
        let secs = total_secs % 60;
        match &self.user_utterance {
            Some(utt) => format!(
                "[{mins:02}:{secs:02}] {} | {} -> user: \"{utt}\"",
                self.app_name, self.action_summary
            ),
            None => format!(
                "[{mins:02}:{secs:02}] {} | {}",
                self.app_name, self.action_summary
            ),
        }
    }

    fn byte_len(&self) -> usize {
        self.app_name.len()
            + self.action_summary.len()
            + self.user_utterance.as_ref().map_or(0, String::len)
    }

    /// Keeps only the leading identifier (the tool name in `tool(args)` summaries) and drops the
    /// utterance: arguments and speech can carry typed text, secure-field content and approval
    /// nonces. A summary that starts with a secret would keep it, so summaries must lead with the
    /// tool name.
    fn redacted_line(&self) -> String {
        let tool = self
            .action_summary
            .chars()
            .take_while(|c| c.is_ascii_alphanumeric() || *c == '_')
            .collect();
        WarmLedgerEntry {
            elapsed_ms: self.elapsed_ms,
            app_name: self.app_name.clone(),
            action_summary: tool,
            user_utterance: None,
        }
        .format_compact()
    }
}

/// Snapshot of the warm ledger that owns its input, so it can run on any thread.
pub struct CompactionJob {
    session_id: String,
    base_seq: u64,
    through_seq: u64,
    prior_summary: String,
    entries: Vec<WarmLedgerEntry>,
    max_bytes: usize,
}

pub struct CompactedContext {
    session_id: String,
    base_seq: u64,
    through_seq: u64,
    summary: String,
}

impl CompactionJob {
    pub fn run(self) -> CompactedContext {
        let mut summary = self.prior_summary;
        for entry in &self.entries {
            if !summary.is_empty() {
                summary.push('\n');
            }
            summary.push_str(&entry.redacted_line());
        }
        while summary.len() > self.max_bytes {
            match summary.find('\n') {
                Some(i) => drop(summary.drain(..=i)),
                None => summary.clear(),
            }
        }
        CompactedContext {
            session_id: self.session_id,
            base_seq: self.base_seq,
            through_seq: self.through_seq,
            summary,
        }
    }
}

fn frame_bytes(packet: &CaptureFramePacket) -> usize {
    packet.overview_jpeg.len() + packet.fovea_crop_jpeg.as_ref().map_or(0, Vec::len)
}

pub struct FourTierMemory {
    max_hot_frames: usize,
    max_hot_bytes: usize,
    hot_bytes_used: usize,
    max_warm_entries: usize,
    max_warm_bytes: usize,
    warm_bytes_used: usize,
    max_vault_keyframes: usize,
    max_vault_bytes: usize,
    vault_bytes_used: usize,
    max_cold_bytes: usize,
    hot_frames: VecDeque<CaptureFramePacket>,
    /// Sequence numbers let a compaction drain exactly the entries it summarized.
    warm_ledger: VecDeque<(u64, WarmLedgerEntry)>,
    next_warm_seq: u64,
    compacted_through_seq: u64,
    vault_order: VecDeque<u64>,
    keyframe_vault: HashMap<u64, Vec<u8>>,
    cold_summary: String,
    active_goal: String,
    session_id: Option<String>,
    policy_generation: u64,
}

impl Default for FourTierMemory {
    fn default() -> Self {
        Self::new(4, 256, 120, 32 * 1024 * 1024)
    }
}

impl FourTierMemory {
    pub fn new(
        max_hot_frames: usize,
        max_warm_entries: usize,
        max_vault_keyframes: usize,
        max_vault_bytes: usize,
    ) -> Self {
        let hot_cap = max_hot_frames.max(1);
        let warm_cap = max_warm_entries.max(1);
        let vault_cap = max_vault_keyframes.max(1);
        Self {
            max_hot_frames: hot_cap,
            max_hot_bytes: 16 * 1024 * 1024,
            hot_bytes_used: 0,
            max_warm_entries: warm_cap,
            max_warm_bytes: 256 * 1024,
            warm_bytes_used: 0,
            max_vault_keyframes: vault_cap,
            max_vault_bytes: max_vault_bytes.max(1024),
            vault_bytes_used: 0,
            max_cold_bytes: 16 * 1024,
            hot_frames: VecDeque::with_capacity(hot_cap),
            warm_ledger: VecDeque::with_capacity(warm_cap),
            next_warm_seq: 1,
            compacted_through_seq: 0,
            vault_order: VecDeque::with_capacity(vault_cap),
            keyframe_vault: HashMap::with_capacity(vault_cap),
            cold_summary: String::new(),
            active_goal: String::new(),
            session_id: None,
            policy_generation: 0,
        }
    }

    pub fn with_byte_limits(
        mut self,
        hot_bytes: usize,
        warm_bytes: usize,
        cold_bytes: usize,
    ) -> Self {
        self.max_hot_bytes = hot_bytes;
        self.max_warm_bytes = warm_bytes;
        self.max_cold_bytes = cold_bytes;
        self
    }

    /// Starts a fresh session; nothing from a previous session survives.
    pub fn begin_session(&mut self, session_id: impl Into<String>) {
        self.clear_session();
        self.session_id = Some(session_id.into());
    }

    /// Returns false when the frame was captured under an older privacy policy or is too large.
    pub fn push_hot_frame(&mut self, packet: CaptureFramePacket, archive_to_vault: bool) -> bool {
        if packet.policy_generation < self.policy_generation {
            return false;
        }
        self.advance_policy_generation(packet.policy_generation);
        let bytes = frame_bytes(&packet);
        if bytes > self.max_hot_bytes {
            return false;
        }
        if archive_to_vault {
            self.store_vault_keyframe(packet.frame_id, packet.overview_jpeg.clone());
        }
        while self.hot_frames.len() >= self.max_hot_frames
            || self.hot_bytes_used + bytes > self.max_hot_bytes
        {
            let Some(evicted) = self.hot_frames.pop_front() else {
                break;
            };
            self.hot_bytes_used -= frame_bytes(&evicted);
        }
        self.hot_bytes_used += bytes;
        self.hot_frames.push_back(packet);
        true
    }

    /// Every stored frame predates the new generation, so a privacy change drops them all.
    /// Raw ledger arguments may hold what the new policy hides, so only redacted history survives.
    pub fn advance_policy_generation(&mut self, policy_generation: u64) {
        if policy_generation <= self.policy_generation {
            return;
        }
        self.policy_generation = policy_generation;
        if let Some(job) = self.begin_compaction() {
            self.finish_compaction(job.run())
                .expect("job built from current state");
        }
        self.warm_ledger.clear();
        self.warm_bytes_used = 0;
        self.hot_frames.clear();
        self.hot_bytes_used = 0;
        self.vault_order.clear();
        self.keyframe_vault.clear();
        self.vault_bytes_used = 0;
    }

    pub fn record_warm_event(&mut self, entry: WarmLedgerEntry) {
        let bytes = entry.byte_len();
        if bytes > self.max_warm_bytes {
            return;
        }
        while self.warm_ledger.len() >= self.max_warm_entries
            || self.warm_bytes_used + bytes > self.max_warm_bytes
        {
            let Some((_, evicted)) = self.warm_ledger.pop_front() else {
                break;
            };
            self.warm_bytes_used -= evicted.byte_len();
        }
        self.warm_bytes_used += bytes;
        self.warm_ledger.push_back((self.next_warm_seq, entry));
        self.next_warm_seq += 1;
    }

    /// Stores under the current policy generation, so a later privacy change purges it.
    pub fn store_vault_keyframe(&mut self, frame_id: u64, redacted_thumbnail_jpeg: Vec<u8>) {
        if redacted_thumbnail_jpeg.len() > self.max_vault_bytes {
            return;
        }
        if let Some(old) = self.keyframe_vault.remove(&frame_id) {
            self.vault_bytes_used = self.vault_bytes_used.saturating_sub(old.len());
            self.vault_order.retain(|&id| id != frame_id);
        }
        while (self.keyframe_vault.len() >= self.max_vault_keyframes
            || self.vault_bytes_used + redacted_thumbnail_jpeg.len() > self.max_vault_bytes)
            && let Some(oldest_id) = self.vault_order.pop_front()
        {
            if let Some(evicted) = self.keyframe_vault.remove(&oldest_id) {
                self.vault_bytes_used = self.vault_bytes_used.saturating_sub(evicted.len());
            }
        }
        self.vault_bytes_used += redacted_thumbnail_jpeg.len();
        self.vault_order.push_back(frame_id);
        self.keyframe_vault
            .insert(frame_id, redacted_thumbnail_jpeg);
    }

    /// Fails closed on any generation mismatch: a newer one means this memory has not purged yet.
    pub fn recall_frame(
        &self,
        session_id: &str,
        policy_generation: u64,
        frame_id: u64,
    ) -> Result<&[u8], ContextError> {
        if self.session_id.as_deref() != Some(session_id) {
            return Err(ContextError::OutOfSession);
        }
        if policy_generation != self.policy_generation {
            return Err(ContextError::Stale);
        }
        self.keyframe_vault
            .get(&frame_id)
            .map(Vec::as_slice)
            .ok_or(ContextError::NotFound)
    }

    /// Keeps the policy generation: it tracks the host's privacy state, not the session.
    pub fn clear_session(&mut self) {
        self.hot_frames.clear();
        self.hot_bytes_used = 0;
        self.warm_ledger.clear();
        self.warm_bytes_used = 0;
        // Skipping a sequence number makes any in-flight compaction stale, even if the next
        // session reuses this session ID.
        self.next_warm_seq += 1;
        self.compacted_through_seq = self.next_warm_seq - 1;
        self.vault_order.clear();
        self.keyframe_vault.clear();
        self.vault_bytes_used = 0;
        self.cold_summary.clear();
        self.active_goal.clear();
        self.session_id = None;
    }

    pub fn hot_frames(&self) -> &VecDeque<CaptureFramePacket> {
        &self.hot_frames
    }

    /// Payload bytes across all tiers, excluding container overhead.
    pub fn bytes_held(&self) -> usize {
        self.hot_bytes_used
            + self.warm_bytes_used
            + self.vault_bytes_used
            + self.cold_summary.len()
            + self.active_goal.len()
    }

    pub fn render_warm_context(&self) -> String {
        self.warm_ledger
            .iter()
            .map(|(_, entry)| entry.format_compact())
            .collect::<Vec<_>>()
            .join("\n")
    }

    /// The goal is pinned outside the ledger so eviction and compaction can never drop it.
    pub fn set_active_goal(&mut self, goal: impl Into<String>) {
        self.active_goal = goal.into();
    }

    pub fn begin_compaction(&self) -> Option<CompactionJob> {
        Some(CompactionJob {
            session_id: self.session_id.clone()?,
            base_seq: self.compacted_through_seq,
            through_seq: self.next_warm_seq - 1,
            prior_summary: self.cold_summary.clone(),
            entries: self.warm_ledger.iter().map(|(_, e)| e.clone()).collect(),
            max_bytes: self.max_cold_bytes,
        })
    }

    /// Rejects results from an ended session, or built on a summary another compaction replaced,
    /// since installing either would leak context across sessions or lose entries.
    pub fn finish_compaction(&mut self, compacted: CompactedContext) -> Result<(), ContextError> {
        if self.session_id.as_deref() != Some(compacted.session_id.as_str()) {
            return Err(ContextError::OutOfSession);
        }
        if compacted.base_seq != self.compacted_through_seq {
            return Err(ContextError::Stale);
        }
        while let Some((seq, _)) = self.warm_ledger.front()
            && *seq <= compacted.through_seq
        {
            let (_, drained) = self.warm_ledger.pop_front().expect("front exists");
            self.warm_bytes_used -= drained.byte_len();
        }
        self.compacted_through_seq = compacted.through_seq;
        self.cold_summary = compacted.summary;
        Ok(())
    }

    /// Context to seed a new provider connection after a rollover: the goal plus redacted
    /// history. Uncompacted warm entries are redacted here too, so timing cannot leak them.
    pub fn rollover_context(&self) -> String {
        let history: Vec<String> = self
            .cold_summary
            .lines()
            .map(str::to_owned)
            .chain(self.warm_ledger.iter().map(|(_, e)| e.redacted_line()))
            .collect();
        let mut out = String::new();
        if !self.active_goal.is_empty() {
            out = format!("Active goal: {}\n", self.active_goal);
        }
        if !history.is_empty() {
            out.push_str("Completed earlier, for reference only:\n");
            out.push_str(&history.join("\n"));
        }
        out
    }

    pub fn cold_summary(&self) -> &str {
        &self.cold_summary
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn warm_ledger_formats_and_session_wipe_clears_all_tiers() {
        let mut mem = FourTierMemory::default();
        mem.record_warm_event(WarmLedgerEntry {
            elapsed_ms: 74_000,
            app_name: "Premiere Pro".into(),
            action_summary: "slider(\"Exposure\", 1.0)".into(),
            user_utterance: Some("No, go back".into()),
        });
        mem.store_vault_keyframe(10, vec![1, 2, 3]);
        assert_eq!(
            mem.render_warm_context(),
            "[01:14] Premiere Pro | slider(\"Exposure\", 1.0) -> user: \"No, go back\""
        );
        mem.clear_session();
        assert!(mem.recall_frame("s1", 0, 10).is_err());
        assert!(mem.render_warm_context().is_empty());
    }
}

#[cfg(test)]
mod session_tests {
    use super::*;
    use fd_protocol::geometry::{DisplayMetrics, LogicalRect};

    fn frame(frame_id: u64, policy_generation: u64, bytes: usize) -> CaptureFramePacket {
        CaptureFramePacket {
            frame_id,
            monotonic_ns: frame_id * 1_000_000,
            policy_generation,
            display: DisplayMetrics {
                display_id: 1,
                bounds: LogicalRect::new(0.0, 0.0, 1512.0, 982.0),
                backing_scale_x: 2.0,
                backing_scale_y: 2.0,
                primary_display_height: 982.0,
            },
            overview_jpeg: vec![0xAB; bytes],
            fovea_crop_jpeg: None,
            fovea_bounds: None,
            applied_opaque_masks: vec![],
        }
    }

    fn entry(ms: u64, action: &str, utterance: Option<&str>) -> WarmLedgerEntry {
        WarmLedgerEntry {
            elapsed_ms: ms,
            app_name: "Mail".into(),
            action_summary: action.into(),
            user_utterance: utterance.map(Into::into),
        }
    }

    fn session_mem() -> FourTierMemory {
        let mut mem = FourTierMemory::default();
        mem.begin_session("s1");
        mem
    }

    #[test]
    fn hot_frames_stay_under_byte_limit() {
        let mut mem = FourTierMemory::new(8, 16, 16, 4096).with_byte_limits(3000, 1024, 1024);
        for id in 0..20 {
            assert!(mem.push_hot_frame(frame(id, 1, 1000), false));
            let held: usize = mem.hot_frames().iter().map(|f| f.overview_jpeg.len()).sum();
            assert!(held <= 3000);
        }
        assert_eq!(mem.hot_frames().len(), 3);
        assert!(!mem.push_hot_frame(frame(99, 1, 3001), false));
    }

    #[test]
    fn warm_ledger_stays_under_byte_limit() {
        let mut mem = FourTierMemory::new(4, 100, 16, 4096).with_byte_limits(4096, 64, 1024);
        for ms in 0..50 {
            mem.record_warm_event(entry(ms, "click(1, 2)", Some("next")));
        }
        assert!(mem.render_warm_context().lines().count() < 50);
        assert!(mem.bytes_held() <= 64);
    }

    #[test]
    fn recall_rejects_other_or_ended_session() {
        let mut mem = session_mem();
        mem.push_hot_frame(frame(7, 1, 10), true);
        assert_eq!(mem.recall_frame("s1", 1, 7).unwrap().len(), 10);
        assert_eq!(
            mem.recall_frame("s2", 1, 7),
            Err(ContextError::OutOfSession)
        );
        mem.clear_session();
        assert_eq!(
            mem.recall_frame("s1", 1, 7),
            Err(ContextError::OutOfSession)
        );
        assert_eq!(
            FourTierMemory::default().recall_frame("s1", 0, 7),
            Err(ContextError::OutOfSession)
        );
    }

    #[test]
    fn recall_rejects_stale_policy_generation() {
        let mut mem = session_mem();
        mem.push_hot_frame(frame(7, 2, 10), true);
        assert_eq!(mem.recall_frame("s1", 1, 7), Err(ContextError::Stale));
        assert_eq!(mem.recall_frame("s1", 2, 8), Err(ContextError::NotFound));
    }

    #[test]
    fn privacy_change_purges_old_generation_frames_and_keyframes() {
        let mut mem = session_mem();
        mem.push_hot_frame(frame(1, 1, 10), true);
        mem.push_hot_frame(frame(2, 1, 10), true);
        mem.advance_policy_generation(2);
        assert!(mem.hot_frames().is_empty());
        assert_eq!(mem.recall_frame("s1", 2, 1), Err(ContextError::NotFound));
        // A frame captured before the change but delivered after it must not re-enter memory.
        assert!(!mem.push_hot_frame(frame(3, 1, 10), true));
        assert_eq!(mem.recall_frame("s1", 2, 3), Err(ContextError::NotFound));
        assert!(mem.push_hot_frame(frame(4, 2, 10), true));
        assert!(mem.recall_frame("s1", 2, 4).is_ok());
    }

    #[test]
    fn newer_frame_generation_implies_privacy_change() {
        let mut mem = session_mem();
        mem.push_hot_frame(frame(1, 1, 10), true);
        mem.push_hot_frame(frame(2, 2, 10), true);
        assert_eq!(mem.hot_frames().len(), 1);
        assert_eq!(mem.recall_frame("s1", 2, 1), Err(ContextError::NotFound));
    }

    #[test]
    fn session_end_releases_all_bytes() {
        let mut mem = session_mem();
        mem.set_active_goal("reply to Sam");
        mem.push_hot_frame(frame(1, 1, 100), true);
        mem.record_warm_event(entry(1, "click(1, 2)", None));
        let job = mem.begin_compaction().unwrap();
        mem.finish_compaction(job.run()).unwrap();
        assert!(mem.bytes_held() > 0);
        mem.clear_session();
        assert_eq!(mem.bytes_held(), 0);
        assert!(mem.rollover_context().is_empty());
    }

    #[test]
    fn compaction_preserves_goal_and_drops_secrets_tokens_and_tool_calls() {
        let mut mem = session_mem();
        mem.set_active_goal("pay the March invoice");
        mem.record_warm_event(entry(1_000, "click(420, 300)", Some("open the invoice")));
        mem.record_warm_event(entry(2_000, "type_text(\"hunter2\")", None));
        mem.record_warm_event(entry(
            3_000,
            "type_text(field=AXSecureTextField, \"4111 1111\")",
            None,
        ));
        mem.record_warm_event(entry(
            4_000,
            "confirmation_required nonce=n-7f3a",
            Some("my pin is 9921"),
        ));
        mem.record_warm_event(entry(5_000, "approve(token=tok-55)", None));

        // The job owns its input, so it can run on another thread while the session continues.
        let job = mem.begin_compaction().unwrap();
        let compacted = std::thread::spawn(move || job.run()).join().unwrap();
        mem.finish_compaction(compacted).unwrap();

        let ctx = mem.rollover_context();
        assert!(ctx.contains("pay the March invoice"));
        assert!(ctx.contains("click"));
        assert!(ctx.contains("type_text"));
        for leaked in [
            "hunter2",
            "4111",
            "AXSecureTextField",
            "n-7f3a",
            "tok-55",
            "9921",
            "420",
        ] {
            assert!(!ctx.contains(leaked), "{leaked} leaked into {ctx}");
        }
        // Without arguments or call syntax, nothing in the restored context can be re-issued.
        assert!(!ctx.contains('('));
        assert!(mem.render_warm_context().is_empty());
    }

    #[test]
    fn compaction_finished_after_session_change_is_discarded() {
        let mut mem = session_mem();
        mem.record_warm_event(entry(1, "click(1, 2)", None));
        let job = mem.begin_compaction().unwrap();
        mem.begin_session("s2");
        assert_eq!(
            mem.finish_compaction(job.run()),
            Err(ContextError::OutOfSession)
        );
        assert!(mem.rollover_context().is_empty());
        assert!(FourTierMemory::default().begin_compaction().is_none());
    }

    #[test]
    fn events_recorded_during_compaction_survive_it() {
        let mut mem = session_mem();
        mem.record_warm_event(entry(1, "click(1, 2)", None));
        let job = mem.begin_compaction().unwrap();
        mem.record_warm_event(entry(2, "scroll(0, 5)", None));
        mem.finish_compaction(job.run()).unwrap();
        assert!(mem.render_warm_context().contains("scroll"));
        assert!(!mem.render_warm_context().contains("click"));
    }

    #[test]
    fn overlapping_compaction_built_on_old_summary_is_rejected() {
        let mut mem = session_mem();
        mem.record_warm_event(entry(1_000, "click(1, 2)", None));
        let older = mem.begin_compaction().unwrap();
        mem.record_warm_event(entry(2_000, "scroll(0, 5)", None));
        let newer = mem.begin_compaction().unwrap();
        mem.finish_compaction(newer.run()).unwrap();
        assert_eq!(mem.finish_compaction(older.run()), Err(ContextError::Stale));
        assert!(mem.cold_summary().contains("scroll"));
    }

    #[test]
    fn compaction_from_ended_session_is_rejected_when_session_id_is_reused() {
        let mut mem = session_mem();
        mem.record_warm_event(entry(1_000, "click(1, 2)", None));
        let first = mem.begin_compaction().unwrap();
        mem.finish_compaction(first.run()).unwrap();
        let leftover = mem.begin_compaction().unwrap();
        mem.begin_session("s1");
        assert_eq!(
            mem.finish_compaction(leftover.run()),
            Err(ContextError::Stale)
        );
        assert!(mem.cold_summary().is_empty());
    }

    #[test]
    fn privacy_change_keeps_only_redacted_history() {
        let mut mem = session_mem();
        mem.set_active_goal("log in");
        mem.record_warm_event(entry(
            1_000,
            "type_text(\"hunter2\")",
            Some("my pin is 9921"),
        ));
        mem.advance_policy_generation(2);
        assert!(mem.render_warm_context().is_empty());
        let ctx = mem.rollover_context();
        assert!(ctx.contains("log in") && ctx.contains("type_text"));
        assert!(!ctx.contains("hunter2") && !ctx.contains("9921"));
    }

    #[test]
    fn cold_summary_stays_under_byte_limit() {
        let mut mem = FourTierMemory::new(4, 256, 16, 4096).with_byte_limits(4096, 64 * 1024, 200);
        mem.begin_session("s1");
        for ms in 0..100 {
            mem.record_warm_event(entry(ms * 1000, "click(1, 2)", None));
            let job = mem.begin_compaction().unwrap();
            mem.finish_compaction(job.run()).unwrap();
            assert!(mem.cold_summary().len() <= 200);
        }
        assert!(mem.cold_summary().contains("[01:39]"));
    }
}
