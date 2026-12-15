//! Bounded session memory buffers for already-redacted frames and action summaries.
//!
//! Current scaffold scope: bounded FIFO frame ring, deterministic action ledger formatting,
//! byte- and count-bounded keyframe vault with insertion-order eviction, and explicit session wipe.

use fd_protocol::driver::CaptureFramePacket;
use serde::{Deserialize, Serialize};
use std::collections::{HashMap, VecDeque};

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
}

pub struct FourTierMemory {
    max_hot_frames: usize,
    max_warm_entries: usize,
    max_vault_keyframes: usize,
    max_vault_bytes: usize,
    vault_bytes_used: usize,
    hot_frames: VecDeque<CaptureFramePacket>,
    warm_ledger: VecDeque<WarmLedgerEntry>,
    vault_order: VecDeque<u64>,
    keyframe_vault: HashMap<u64, Vec<u8>>,
    cold_summary: String,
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
            max_warm_entries: warm_cap,
            max_vault_keyframes: vault_cap,
            max_vault_bytes: max_vault_bytes.max(1024),
            vault_bytes_used: 0,
            hot_frames: VecDeque::with_capacity(hot_cap),
            warm_ledger: VecDeque::with_capacity(warm_cap),
            vault_order: VecDeque::with_capacity(vault_cap),
            keyframe_vault: HashMap::with_capacity(vault_cap),
            cold_summary: String::new(),
        }
    }

    pub fn push_hot_frame(&mut self, packet: CaptureFramePacket, archive_to_vault: bool) {
        if archive_to_vault {
            self.store_vault_keyframe(packet.frame_id, packet.overview_jpeg.clone());
        }
        while self.hot_frames.len() >= self.max_hot_frames {
            self.hot_frames.pop_front();
        }
        self.hot_frames.push_back(packet);
    }

    pub fn record_warm_event(&mut self, entry: WarmLedgerEntry) {
        while self.warm_ledger.len() >= self.max_warm_entries {
            self.warm_ledger.pop_front();
        }
        self.warm_ledger.push_back(entry);
    }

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
        self.keyframe_vault.insert(frame_id, redacted_thumbnail_jpeg);
    }

    pub fn recall_frame(&self, frame_id: u64) -> Option<&[u8]> {
        self.keyframe_vault.get(&frame_id).map(Vec::as_slice)
    }

    pub fn clear_session(&mut self) {
        self.hot_frames.clear();
        self.warm_ledger.clear();
        self.vault_order.clear();
        self.keyframe_vault.clear();
        self.vault_bytes_used = 0;
        self.cold_summary.clear();
    }

    pub fn hot_frames(&self) -> &VecDeque<CaptureFramePacket> {
        &self.hot_frames
    }

    pub fn render_warm_context(&self) -> String {
        self.warm_ledger
            .iter()
            .map(WarmLedgerEntry::format_compact)
            .collect::<Vec<_>>()
            .join("\n")
    }

    pub fn update_cold_summary(&mut self, summary: String) {
        self.cold_summary = summary;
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
        assert!(mem.recall_frame(10).is_none());
        assert!(mem.render_warm_context().is_empty());
    }
}
