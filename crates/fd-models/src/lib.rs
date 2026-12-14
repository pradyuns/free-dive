//! Model-agnostic remote streaming adapters (Zero local VLM weights).
//! - Adapter A (`OmniWsConfig`): Gemini Live API, OpenAI Realtime API.
//! - Adapter B (`VisionSttConfig`): Claude, Grok, Fireworks/Together/Baseten/vLLM/SGLang (Qwen3-VL, UI-TARS).

use fd_protocol::driver::CaptureFramePacket;
use fd_protocol::models::{ModelAdapterKind, ModelOutputEvent};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use thiserror::Error;

#[derive(Debug, Error)]
pub enum ModelSessionError {
    #[error("transport disconnected: {0}")]
    Transport(String),
    #[error("authentication missing for provider {0}")]
    MissingCredentials(String),
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct OmniWsConfig {
    pub provider_name: String,
    pub websocket_url: String,
    pub model_id: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct VisionSttConfig {
    pub vision_base_url: String,
    pub vision_model_id: String,
    pub stt_websocket_url: String,
}

pub trait ModelSession: Send + Sync {
    fn adapter_kind(&self) -> ModelAdapterKind;
    fn push_frame(&mut self, frame: &CaptureFramePacket) -> Result<(), ModelSessionError>;
    fn push_pcm16_audio(&mut self, samples_16khz: &[i16]) -> Result<(), ModelSessionError>;
    fn drain_events(&mut self) -> Vec<ModelOutputEvent>;
}

/// Canonical tool declarations exposed identically across Omni-WS and Vision+STT backends
/// so any model can drive Skydive-style desktop ink, checklists, bursts, and memory recall.
pub fn desktop_tool_declarations() -> Value {
    json!([
        {
            "name": "draw_text",
            "description": "Render silent floating text directly on the capture-excluded desktop overlay.",
            "parameters": {
                "type": "object",
                "properties": {
                    "id": { "type": "string" },
                    "text": { "type": "string" },
                    "x_mille": { "type": "integer", "minimum": 0, "maximum": 1000 },
                    "y_mille": { "type": "integer", "minimum": 0, "maximum": 1000 }
                },
                "required": ["id", "text", "x_mille", "y_mille"]
            }
        },
        {
            "name": "draw_svg",
            "description": "Draw vector reference sketches, arrows, or highlights on the transparent desktop overlay.",
            "parameters": {
                "type": "object",
                "properties": {
                    "id": { "type": "string" },
                    "x_mille": { "type": "integer" },
                    "y_mille": { "type": "integer" },
                    "width_mille": { "type": "integer" },
                    "height_mille": { "type": "integer" },
                    "svg_markup": { "type": "string" }
                },
                "required": ["id", "x_mille", "y_mille", "width_mille", "height_mille", "svg_markup"]
            }
        },
        {
            "name": "pin_checklist",
            "description": "Pin or update a live visual scratchpad checklist beside the user's active workspace.",
            "parameters": {
                "type": "object",
                "properties": {
                    "id": { "type": "string" },
                    "title": { "type": "string" },
                    "items": { "type": "array", "items": { "type": "string" } }
                },
                "required": ["id", "title", "items"]
            }
        },
        {
            "name": "execute_action_burst",
            "description": "Execute a guarded 1-8 step UI/shortcut burst locally with <2ms physical mouse and voice barge-in tripwires.",
            "parameters": {
                "type": "object",
                "properties": {
                    "burst_id": { "type": "string" },
                    "steps": { "type": "array" }
                },
                "required": ["burst_id", "steps"]
            }
        },
        {
            "name": "recall_frame",
            "description": "Fetch an archived historical keyframe thumbnail from the client RAM vault by frame_id.",
            "parameters": {
                "type": "object",
                "properties": {
                    "frame_id": { "type": "integer" }
                },
                "required": ["frame_id"]
            }
        }
    ])
}
