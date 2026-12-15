//! Model-agnostic remote streaming adapter contracts & validated tool decoders.
//! - Adapter A (`OmniWsConfig`): Gemini Live API, OpenAI Realtime API.
//! - Adapter B (`VisionSttConfig`): Claude, Grok, Fireworks/Together/Baseten/vLLM/SGLang.
//!   `claude` implements it on Claude Haiku 5.5.

pub mod claude;

use fd_protocol::actions::ActionStep;
use fd_protocol::driver::CaptureFramePacket;
use fd_protocol::geometry::{LogicalRect, NormalizedPoint};
use fd_protocol::models::{ModelAdapterKind, ModelOutputEvent};
use fd_protocol::overlay::{ChecklistItem, InkColor, InkCommand, VectorShape};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use std::sync::LazyLock;
use thiserror::Error;

#[derive(Debug, Error)]
pub enum ModelSessionError {
    #[error("transport disconnected: {0}")]
    Transport(String),
    #[error("authentication missing for provider {0}")]
    MissingCredentials(String),
    #[error("invalid tool call payload: {0}")]
    InvalidToolPayload(String),
    #[error("endpoint or settings unusable: {0}")]
    Capability(String),
    #[error("stale or missing {0}; output discarded")]
    Stale(&'static str),
    #[error("response incomplete ({0}); nothing dispatched")]
    Incomplete(String),
    #[error("the provider declined the request")]
    Refused,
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
    /// Start a fresh conversation once a request's prompt reaches this many tokens.
    pub renew_at_input_tokens: u64,
    /// How long the provider keeps the cached prompt prefix: 0 (no caching) or 300 (5 minutes).
    pub prompt_cache_ttl_secs: u32,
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

// Tool parameters are embedded in larger schemas, so avoid document-relative refs.
fn item_schema<T: schemars::JsonSchema>() -> schemars::Schema {
    let mut settings = schemars::generate::SchemaSettings::default();
    settings.inline_subschemas = true;
    settings.into_generator().subschema_for::<T>()
}

fn valid_id(id: &str, max: usize) -> bool {
    (1..=max).contains(&id.len())
        && id
            .bytes()
            .all(|c| c.is_ascii_alphanumeric() || matches!(c, b'-' | b'_'))
}

// Only immutable schemas are shared. Callers still own their mutable JSON.
static DESKTOP_TOOLS: LazyLock<Value> = LazyLock::new(build_desktop_tools);

/// Canonical tool declarations aligned 1:1 with `InkCommand`, `SpeculativeActionBurst`, and `RecallKeyframe`.
/// Raw `<svg>` or HTML markup is structurally excluded; `HostUiCommand` is never exposed to models.
pub fn desktop_tool_declarations() -> Value {
    DESKTOP_TOOLS.clone()
}

fn build_desktop_tools() -> Value {
    json!([
        {
            "name": "draw_text",
            "description": "Render or update silent floating text on the click-through desktop ink canvas.",
            "parameters": {
                "type": "object",
                "properties": {
                    "id": { "type": "string", "pattern": "^[A-Za-z0-9_-]{1,64}$" },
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
            "description": "Draw bounded geometric vector primitives (line, arrow, rect, circle, polyline, label) on the desktop ink canvas. Container is in capture thousandths. Shape coordinates are global logical points inside the container.",
            "parameters": {
                "type": "object",
                "properties": {
                    "id": { "type": "string", "pattern": "^[A-Za-z0-9_-]{1,64}$" },
                    "x_mille": { "type": "integer", "minimum": 0, "maximum": 1000 },
                    "y_mille": { "type": "integer", "minimum": 0, "maximum": 1000 },
                    "width_mille": { "type": "integer", "minimum": 1, "maximum": 1000 },
                    "height_mille": { "type": "integer", "minimum": 1, "maximum": 1000 },
                    "shapes": { "type": "array", "minItems": 1, "maxItems": 64, "items": item_schema::<VectorShape>() },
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
                    "id": { "type": "string", "pattern": "^[A-Za-z0-9_-]{1,64}$" },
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
                                "id": { "type": "string", "pattern": "^[A-Za-z0-9_-]{1,32}$" },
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
                    "checklist_id": { "type": "string", "pattern": "^[A-Za-z0-9_-]{1,64}$" },
                    "item_id": { "type": "string", "pattern": "^[A-Za-z0-9_-]{1,32}$" },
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
                    "id": { "type": "string", "pattern": "^[A-Za-z0-9_-]{1,64}$" },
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
                    "target_id": { "type": "string", "pattern": "^[A-Za-z0-9_-]{1,64}$" }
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
                    "steps": { "type": "array", "minItems": 1, "maxItems": 8, "items": item_schema::<ActionStep>() }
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
#[serde(deny_unknown_fields)]
struct DrawVectorArgs {
    id: String,
    x_mille: u16,
    y_mille: u16,
    width_mille: u16,
    height_mille: u16,
    shapes: Vec<VectorShape>,
    ttl_ms: Option<u64>,
}

fn valid_shape(shape: &VectorShape, bounds: LogicalRect) -> bool {
    let inside = |p: &fd_protocol::geometry::LogicalPoint| {
        p.x >= bounds.x
            && p.x <= bounds.x + bounds.width
            && p.y >= bounds.y
            && p.y <= bounds.y + bounds.height
    };
    let stroke = |w: &f32| (1.0..=12.).contains(w);
    match shape {
        VectorShape::Line {
            from,
            to,
            stroke_width,
            ..
        }
        | VectorShape::Arrow {
            from,
            to,
            stroke_width,
            ..
        } => inside(from) && inside(to) && stroke(stroke_width),
        VectorShape::Rect {
            bounds: r,
            stroke_width,
            ..
        } => {
            r.is_valid()
                && stroke(stroke_width)
                && r.x >= bounds.x
                && r.y >= bounds.y
                && r.x + r.width <= bounds.x + bounds.width
                && r.y + r.height <= bounds.y + bounds.height
        }
        VectorShape::Circle {
            center,
            radius,
            stroke_width,
            ..
        } => {
            *radius > 0.
                && stroke(stroke_width)
                && center.x - radius >= bounds.x
                && center.y - radius >= bounds.y
                && center.x + radius <= bounds.x + bounds.width
                && center.y + radius <= bounds.y + bounds.height
        }
        VectorShape::Polyline {
            points,
            stroke_width,
            ..
        } => (2..=256).contains(&points.len()) && points.iter().all(inside) && stroke(stroke_width),
        VectorShape::Label {
            at,
            text,
            font_size_px,
            ..
        } => inside(at) && text.chars().count() <= 240 && (11..=64).contains(font_size_px),
    }
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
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
#[serde(deny_unknown_fields)]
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
    let invalid =
        || ModelSessionError::InvalidToolPayload(format!("invalid {tool_name} arguments"));
    // These tools already use the wire shape. Set the tag from the tool name only.
    if matches!(
        tool_name,
        "update_checklist_item" | "clear_ink" | "update_scoreboard"
    ) {
        let mut payload = args;
        let obj = payload.as_object_mut().ok_or_else(invalid)?;
        if obj.contains_key("op") || obj.get("target_id").is_some_and(Value::is_null) {
            return Err(invalid());
        }
        obj.insert("op".into(), Value::String(tool_name.into()));
        let cmd: InkCommand = serde_json::from_value(payload).map_err(|_| invalid())?;
        let valid = match &cmd {
            InkCommand::ClearInk { target_id } => {
                target_id.as_ref().is_none_or(|id| valid_id(id, 64))
            }
            InkCommand::UpdateChecklistItem {
                checklist_id,
                item_id,
                ..
            } => valid_id(checklist_id, 64) && valid_id(item_id, 32),
            InkCommand::UpdateScoreboard { id, entries } => {
                valid_id(id, 64)
                    && (1..=8).contains(&entries.len())
                    && entries
                        .iter()
                        .all(|e| e.label.chars().count() <= 48 && e.anchor.is_none())
            }
            _ => false,
        };
        return valid
            .then_some(ModelOutputEvent::Ink(cmd))
            .ok_or_else(invalid);
    }
    if !args
        .get("id")
        .and_then(Value::as_str)
        .is_some_and(|id| valid_id(id, 64))
        || args
            .get("ttl_ms")
            .is_some_and(|ttl| !ttl.as_u64().is_some_and(|v| (250..=60000).contains(&v)))
    {
        return Err(invalid());
    }
    match tool_name {
        "draw_vector" => {
            let a: DrawVectorArgs = serde_json::from_value(args).map_err(|_| invalid())?;
            if !capture_bounds.is_valid()
                || a.width_mille == 0
                || a.height_mille == 0
                || a.x_mille.saturating_add(a.width_mille) > 1000
                || a.y_mille.saturating_add(a.height_mille) > 1000
                || !(1..=64).contains(&a.shapes.len())
            {
                return Err(invalid());
            }
            let bounds = LogicalRect::new(
                capture_bounds.x + capture_bounds.width * f64::from(a.x_mille) / 1000.,
                capture_bounds.y + capture_bounds.height * f64::from(a.y_mille) / 1000.,
                capture_bounds.width * f64::from(a.width_mille) / 1000.,
                capture_bounds.height * f64::from(a.height_mille) / 1000.,
            );
            if !bounds.is_valid() || !a.shapes.iter().all(|shape| valid_shape(shape, bounds)) {
                return Err(invalid());
            }
            Ok(ModelOutputEvent::Ink(InkCommand::DrawVector {
                id: a.id,
                bounds,
                shapes: a.shapes,
                ttl_ms: a.ttl_ms,
            }))
        }
        "draw_text" => {
            let parsed: DrawTextArgs = serde_json::from_value(args)
                .map_err(|e| ModelSessionError::InvalidToolPayload(e.to_string()))?;
            let norm = NormalizedPoint::try_new(parsed.x_mille, parsed.y_mille)
                .map_err(|e| ModelSessionError::InvalidToolPayload(e.to_string()))?;
            let position = norm
                .to_logical_checked(capture_bounds)
                .map_err(|e| ModelSessionError::InvalidToolPayload(e.to_string()))?;
            let font_size_px = parsed.font_size_px.unwrap_or(16);
            if !(11..=64).contains(&font_size_px) || parsed.text.chars().count() > 240 {
                return Err(invalid());
            }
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
            if !(1..=20).contains(&parsed.items.len())
                || parsed.title.chars().count() > 120
                || parsed
                    .items
                    .iter()
                    .any(|i| !valid_id(&i.id, 32) || i.label.chars().count() > 140)
            {
                return Err(invalid());
            }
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
    #[test]
    fn vector_coordinates_are_global_and_bounds_are_checked() {
        let capture = LogicalRect::new(-1000., 200., 1000., 500.);
        let mut args = json!({
            "id":"layer", "x_mille":100, "y_mille":200, "width_mille":300, "height_mille":400,
            "shapes":[{"kind":"line","from":{"x":-890,"y":310},"to":{"x":-610,"y":490},
                "color":"blue","stroke_width":2}]
        });
        let decoded = decode_ink_tool_call("draw_vector", args.clone(), capture).unwrap();
        let ModelOutputEvent::Ink(InkCommand::DrawVector { bounds, .. }) = decoded else {
            panic!()
        };
        assert_eq!(bounds, LogicalRect::new(-900., 300., 300., 200.));
        args["shapes"][0]["from"]["x"] = json!(10);
        assert!(decode_ink_tool_call("draw_vector", args.clone(), capture).is_err());
        args["shapes"][0]["from"]["x"] = json!(-890);
        args["id"] = json!("bad/id");
        assert!(decode_ink_tool_call("draw_vector", args, capture).is_err());
    }

    #[test]
    fn ink_updates_validate_ids_and_do_not_accept_a_model_supplied_tag() {
        let bounds = LogicalRect::new(0., 0., 100., 100.);
        for (tool, args) in [
            ("clear_ink", json!({})),
            ("clear_ink", json!({"target_id":"layer"})),
            (
                "update_checklist_item",
                json!({"checklist_id":"todos","item_id":"one","checked":true}),
            ),
            (
                "update_scoreboard",
                json!({"id":"game","entries":[{"label":"me","score":1}]}),
            ),
        ] {
            assert!(decode_ink_tool_call(tool, args, bounds).is_ok());
        }
        for args in [
            json!({"target_id":""}),
            json!({"target_id":null}),
            json!({"op":"clear_ink"}),
        ] {
            assert!(decode_ink_tool_call("clear_ink", args, bounds).is_err());
        }
    }

    #[test]
    fn callers_can_edit_declarations_without_changing_later_requests() {
        let mut tools = desktop_tool_declarations();
        tools[0]["parameters"]["type"] = json!("changed");
        assert_eq!(desktop_tool_declarations(), build_desktop_tools());
    }

    #[test]
    fn schemas_have_inline_variants_and_keys_have_no_free_form_aliases() {
        let tools = desktop_tool_declarations();
        for (tool, field, count) in [
            ("draw_vector", "shapes", 6),
            ("execute_action_burst", "steps", 7),
        ] {
            let entry = tools
                .as_array()
                .unwrap()
                .iter()
                .find(|t| t["name"] == tool)
                .unwrap();
            let schema = &entry["parameters"]["properties"][field]["items"];
            assert_eq!(schema["oneOf"].as_array().unwrap().len(), count);
            assert!(!schema.to_string().contains("$ref"));
        }
        for alias in ["Return", "kp_enter", "cmd+enter", " "] {
            assert!(
                serde_json::from_value::<ActionStep>(
                    json!({"kind":"shortcut", "key":alias, "modifiers":[]})
                )
                .is_err()
            );
        }
    }
}
