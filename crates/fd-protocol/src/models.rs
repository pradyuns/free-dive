use crate::actions::SpeculativeActionBurst;
use crate::overlay::OverlayCommand;
use serde::{Deserialize, Serialize};

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ModelAdapterKind {
    /// Adapter A: Native Omni-Stream WebSockets (Gemini Live API, OpenAI Realtime API).
    OmniWebSocket,
    /// Adapter B: Universal Vision + `<150 ms` Streaming STT (Claude, Grok, Fireworks/Together/vLLM Qwen3-VL, UI-TARS).
    VisionPlusStt,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(tag = "event", rename_all = "snake_case")]
pub enum ModelOutputEvent {
    Overlay(OverlayCommand),
    ActionBurst(SpeculativeActionBurst),
    RecallKeyframe { keyframe_id: u64 },
    NoOpChatterIgnored,
}
