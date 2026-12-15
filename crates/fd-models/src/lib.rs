//! Model-agnostic remote streaming adapter contracts & validated tool decoders.
//! - Adapter A (`OmniWsConfig`): Gemini Live API, OpenAI Realtime API.
//! - Adapter B (`VisionSttConfig`): Claude, Grok, Fireworks/Together/Baseten/vLLM/SGLang.

use fd_protocol::driver::CaptureFramePacket;
use fd_protocol::geometry::{LogicalRect, NormalizedPoint};
use fd_protocol::models::{ModelAdapterKind, ModelOutputEvent};
use fd_protocol::overlay::{ChecklistItem, InkColor, InkCommand};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use thiserror::Error;

#[derive(Debug, Error)]
pub enum ModelSessionError {
    #[error("transport disconnected: {0}")]
    Transport(String),
    #[error("authentication missing for provider {0}")]
    MissingCredentials(String),
    #[error("invalid tool call payload: {0}")]
    InvalidToolPayload(String),
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct OmniWsConfig {
    pub provider_name: String,
    pub websocket_url: String,
    pub model_id: String,
    pub input_sample_rate_hz: u32,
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
    fn push_pcm16_audio(
        &mut self,
        sample_rate_hz: u32,
        samples: &[i16],
    ) -> Result<(), ModelSessionError>;
    fn drain_events(&mut self) -> Vec<ModelOutputEvent>;
}

/// Canonical tool declarations aligned 1:1 with `InkCommand`, `SpeculativeActionBurst`, and `RecallKeyframe`.
/// Raw `<svg>` or HTML markup is structurally excluded; `HostUiCommand` is never exposed to models.
pub fn desktop_tool_declarations() -> Value {
    json!([
        {
            "name": "draw_text",
            "description": "Render or update silent floating text on the click-through desktop ink canvas.",
            "parameters": {
                "type": "object",
                "properties": {
                    "id": { "type": "string", "maxLength": 64 },
                    "text": { "type": "string", "maxLength": 240 },
                    "x_mille": { "type": "integer", "minimum": 0, "maximum": 1000 },
                    "y_mille": { "type": "integer", "minimum": 0, "maximum": 1000 },
                    "color": { "type": "string", "enum": ["white", "red", "amber", "green", "cyan", "blue"] },
                    "font_size_px": { "type": "integer", "minimum": 11, "maximum": 64 },
                    "ttl_ms": { "type": "integer", "minimum": 250, "maximum": 60000 }
                },
                "required": ["id", "text", "x_mille", "y_mille"]
            }
        },
        {
            "name": "draw_vector",
            "description": "Draw bounded geometric vector primitives (line, arrow, rect, circle, polyline, label) on the desktop ink canvas. Raw SVG/HTML is rejected.",
            "parameters": {
                "type": "object",
                "properties": {
                    "id": { "type": "string", "maxLength": 64 },
                    "x_mille": { "type": "integer", "minimum": 0, "maximum": 1000 },
                    "y_mille": { "type": "integer", "minimum": 0, "maximum": 1000 },
                    "width_mille": { "type": "integer", "minimum": 1, "maximum": 1000 },
                    "height_mille": { "type": "integer", "minimum": 1, "maximum": 1000 },
                    "shapes": { "type": "array", "minItems": 1, "maxItems": 64 },
                    "ttl_ms": { "type": "integer", "minimum": 250, "maximum": 60000 }
                },
                "required": ["id", "x_mille", "y_mille", "width_mille", "height_mille", "shapes"]
            }
        },
        {
            "name": "pin_checklist",
            "description": "Pin a structured checklist card beside the workspace.",
            "parameters": {
                "type": "object",
                "properties": {
                    "id": { "type": "string", "maxLength": 64 },
                    "title": { "type": "string", "maxLength": 120 },
                    "x_mille": { "type": "integer", "minimum": 0, "maximum": 1000 },
                    "y_mille": { "type": "integer", "minimum": 0, "maximum": 1000 },
                    "items": {
                        "type": "array",
                        "minItems": 1,
                        "maxItems": 20,
                        "items": {
                            "type": "object",
                            "properties": {
                                "id": { "type": "string", "maxLength": 32 },
                                "label": { "type": "string", "maxLength": 140 },
                                "checked": { "type": "boolean" }
                            },
                            "required": ["id", "label", "checked"]
                        }
                    }
                },
                "required": ["id", "title", "x_mille", "y_mille", "items"]
            }
        },
        {
            "name": "update_checklist_item",
            "description": "Toggle a checklist item's completion state by checklist_id and item_id.",
            "parameters": {
                "type": "object",
                "properties": {
                    "checklist_id": { "type": "string" },
                    "item_id": { "type": "string" },
                    "checked": { "type": "boolean" }
                },
                "required": ["checklist_id", "item_id", "checked"]
            }
        },
        {
            "name": "update_scoreboard",
            "description": "Render or update live scoreboard counters.",
            "parameters": {
                "type": "object",
                "properties": {
                    "id": { "type": "string" },
                    "entries": {
                        "type": "array",
                        "minItems": 1,
                        "maxItems": 8,
                        "items": {
                            "type": "object",
                            "properties": {
                                "label": { "type": "string", "maxLength": 48 },
                                "score": { "type": "integer" }
                            },
                            "required": ["label", "score"]
                        }
                    }
                },
                "required": ["id", "entries"]
            }
        },
        {
            "name": "clear_ink",
            "description": "Clear a specific ink element by target_id, or omit target_id to clear all model ink.",
            "parameters": {
                "type": "object",
                "properties": {
                    "target_id": { "type": "string" }
                }
            }
        },
        {
            "name": "execute_action_burst",
            "description": "Submit a 1-8 step desktop action plan (move, click, drag, type_text, shortcut, scroll, wait) for fail-closed authorization.",
            "parameters": {
                "type": "object",
                "properties": {
                    "burst_id": { "type": "string" },
                    "steps": { "type": "array", "minItems": 1, "maxItems": 8 }
                },
                "required": ["burst_id", "steps"]
            }
        },
        {
            "name": "recall_frame",
            "description": "Recall an archived session keyframe thumbnail by frame_id.",
            "parameters": {
                "type": "object",
                "properties": {
                    "frame_id": { "type": "integer", "minimum": 0 }
                },
                "required": ["frame_id"]
            }
        }
    ])
}

#[derive(Deserialize)]
struct DrawTextArgs {
    id: String,
    text: String,
    x_mille: u16,
    y_mille: u16,
    color: Option<InkColor>,
    font_size_px: Option<u16>,
    ttl_ms: Option<u64>,
}

#[derive(Deserialize)]
struct PinChecklistArgs {
    id: String,
    title: String,
    x_mille: u16,
    y_mille: u16,
    items: Vec<ChecklistItem>,
}

/// Validates and converts normalized model tool arguments into typed `ModelOutputEvent`s.
pub fn decode_ink_tool_call(
    tool_name: &str,
    args: Value,
    capture_bounds: LogicalRect,
) -> Result<ModelOutputEvent, ModelSessionError> {
    match tool_name {
        "draw_text" => {
            let parsed: DrawTextArgs = serde_json::from_value(args)
                .map_err(|e| ModelSessionError::InvalidToolPayload(e.to_string()))?;
            let norm = NormalizedPoint::try_new(parsed.x_mille, parsed.y_mille)
                .map_err(|e| ModelSessionError::InvalidToolPayload(e.to_string()))?;
            let position = norm
                .to_logical_checked(capture_bounds)
                .map_err(|e| ModelSessionError::InvalidToolPayload(e.to_string()))?;
            let font_size_px = parsed.font_size_px.unwrap_or(16).clamp(11, 64);
            Ok(ModelOutputEvent::Ink(InkCommand::DrawText {
                id: parsed.id,
                text: parsed.text,
                position,
                color: parsed.color.unwrap_or(InkColor::White),
                font_size_px,
                ttl_ms: parsed.ttl_ms,
            }))
        }
        "pin_checklist" => {
            let parsed: PinChecklistArgs = serde_json::from_value(args)
                .map_err(|e| ModelSessionError::InvalidToolPayload(e.to_string()))?;
            let norm = NormalizedPoint::try_new(parsed.x_mille, parsed.y_mille)
                .map_err(|e| ModelSessionError::InvalidToolPayload(e.to_string()))?;
            let anchor = norm
                .to_logical_checked(capture_bounds)
                .map_err(|e| ModelSessionError::InvalidToolPayload(e.to_string()))?;
            Ok(ModelOutputEvent::Ink(InkCommand::PinChecklist {
                id: parsed.id,
                title: parsed.title,
                anchor,
                items: parsed.items,
            }))
        }
        other => Err(ModelSessionError::InvalidToolPayload(format!(
            "unsupported ink tool `{other}`"
        ))),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn draw_text_decoder_converts_normalized_coords_and_rejects_out_of_bounds() {
        let bounds = LogicalRect::new(0.0, 0.0, 1440.0, 900.0);
        let ok_evt = decode_ink_tool_call(
            "draw_text",
            json!({
                "id": "hello",
                "text": "Listening",
                "x_mille": 500,
                "y_mille": 100,
                "color": "red",
                "font_size_px": 28
            }),
            bounds,
        )
        .unwrap();

        match ok_evt {
            ModelOutputEvent::Ink(InkCommand::DrawText {
                position,
                color,
                font_size_px,
                ..
            }) => {
                assert_eq!(position.x, 720.0);
                assert_eq!(position.y, 90.0);
                assert_eq!(color, InkColor::Red);
                assert_eq!(font_size_px, 28);
            }
            other => panic!("unexpected event: {other:?}"),
        }

        assert!(
            decode_ink_tool_call(
                "draw_text",
                json!({ "id": "bad", "text": "x", "x_mille": 1500, "y_mille": 10 }),
                bounds
            )
            .is_err()
        );
    }
}
