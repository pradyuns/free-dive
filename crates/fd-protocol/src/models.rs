use crate::actions::SpeculativeActionBurst;
use crate::overlay::InkCommand;
use serde::{Deserialize, Serialize};

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ModelAdapterKind {
    /// Adapter A: Realtime WebSocket audio/frame sessions (e.g., Gemini Live API, OpenAI Realtime API).
    OmniWebSocket,
    /// Adapter B: Vision LLM + streaming STT (e.g., Claude, Grok, Fireworks/Together/vLLM/SGLang).
    VisionPlusStt,
}

/// Untrusted events decoded from a remote model response.
/// Notice `HostUiCommand` is structurally unrepresentable here.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(tag = "event", rename_all = "snake_case")]
pub enum ModelOutputEvent {
    Ink(InkCommand),
    ActionBurst(SpeculativeActionBurst),
    RecallKeyframe { frame_id: u64 },
    NoOpChatterIgnored,
}
