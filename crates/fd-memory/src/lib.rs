//! 4-Tier Long-Horizon Video/Audio Memory keeping TTFT flat across hour-long sessions.
//! - Tier 1 Hot (`4-6s`, `<3k` visual tokens): Current frame + recent diff frames + foveal crop.
//! - Tier 2 Warm (`0-5m`, `0 ms` LLM cost): Deterministic OS/action diff ledger.
//! - Tier 3 Local RAM Keyframe Vault: Scene-cut thumbnails retrievable via `recall_frame(id)`.
//! - Tier 4 Cold Async Compactor (`>5m`): Out-of-band ledger summary enabling WS session rotation.

use fd_protocol::driver::CaptureFramePacket;
use serde::{Deserialize, Serialize};
use std::collections::{BTreeMap, VecDeque};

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
    hot_frames: VecDeque<CaptureFramePacket>,
    warm_ledger: VecDeque<WarmLedgerEntry>,
    keyframe_vault: BTreeMap<u64, Vec<u8>>,
    cold_summary: String,
}

impl Default for FourTierMemory {
    fn default() -> Self {
        Self::new(4, 256, 180)
    }
}

impl FourTierMemory {
    pub fn new(max_hot_frames: usize, max_warm_entries: usize, max_vault_keyframes: usize) -> Self {
        Self {
            max_hot_frames,
            max_warm_entries,
            max_vault_keyframes,
            hot_frames: VecDeque::with_capacity(max_hot_frames),
            warm_ledger: VecDeque::with_capacity(max_warm_entries),
            keyframe_vault: BTreeMap::new(),
            cold_summary: String::new(),
        }
    }

    pub fn push_hot_frame(&mut self, packet: CaptureFramePacket, archive_to_vault: bool) {
        if archive_to_vault {
            self.store_vault_keyframe(packet.frame_id, packet.overview_jpeg.clone());
        }
        if self.hot_frames.len() >= self.max_hot_frames {
            self.hot_frames.pop_front();
        }
        self.hot_frames.push_back(packet);
    }

    pub fn record_warm_event(&mut self, entry: WarmLedgerEntry) {
        if self.warm_ledger.len() >= self.max_warm_entries {
            self.warm_ledger.pop_front();
        }
        self.warm_ledger.push_back(entry);
    }

    pub fn store_vault_keyframe(&mut self, frame_id: u64, thumbnail_jpeg: Vec<u8>) {
        if self.keyframe_vault.len() >= self.max_vault_keyframes
            && let Some((&oldest_id, _)) = self.keyframe_vault.iter().next()
        {
            self.keyframe_vault.remove(&oldest_id);
        }
        self.keyframe_vault.insert(frame_id, thumbnail_jpeg);
    }

    pub fn recall_frame(&self, frame_id: u64) -> Option<&[u8]> {
        self.keyframe_vault.get(&frame_id).map(Vec::as_slice)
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
    fn warm_ledger_formats_premiere_undo_entry() {
        let mut mem = FourTierMemory::default();
        mem.record_warm_event(WarmLedgerEntry {
            elapsed_ms: 74_000,
            app_name: "Premiere Pro".into(),
            action_summary: "slider(\"Exposure\", 1.0)".into(),
            user_utterance: Some("No, go back".into()),
        });
        assert_eq!(
            mem.render_warm_context(),
            "[01:14] Premiere Pro | slider(\"Exposure\", 1.0) -> user: \"No, go back\""
        );
    }
}
