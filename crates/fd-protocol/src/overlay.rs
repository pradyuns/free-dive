use crate::geometry::{LogicalPoint, LogicalRect};
use serde::{Deserialize, Serialize};

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum OrbVisualState {
    Idle,
    Listening,
    Acting,
    AwaitingConfirmation,
    Paused,
    PrivacyShieldActive,
}

#[derive(schemars::JsonSchema, Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum InkColor {
    White,
    Red,
    Amber,
    Green,
    Cyan,
    Blue,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ChecklistItem {
    pub id: String,
    pub label: String,
    pub checked: bool,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct ScoreEntry {
    pub label: String,
    pub score: i64,
    pub anchor: Option<LogicalPoint>,
}

/// All points use global logical coordinates, including points inside DrawVector bounds.
///
/// Security invariant: models NEVER supply raw `<svg>` or HTML markup (`innerHTML` is banned).
/// Every shape is constructed via `createElementNS` + numeric validation + `textContent`
/// under `Content-Security-Policy: default-src 'none'; script-src 'self'; style-src 'self'`.
#[derive(schemars::JsonSchema, Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case", deny_unknown_fields)]
pub enum VectorShape {
    Line {
        from: LogicalPoint,
        to: LogicalPoint,
        color: InkColor,
        stroke_width: f32,
    },
    Arrow {
        from: LogicalPoint,
        to: LogicalPoint,
        color: InkColor,
        stroke_width: f32,
    },
    Rect {
        bounds: LogicalRect,
        color: InkColor,
        stroke_width: f32,
    },
    Circle {
        center: LogicalPoint,
        radius: f64,
        color: InkColor,
        stroke_width: f32,
    },
    Polyline {
        points: Vec<LogicalPoint>,
        color: InkColor,
        stroke_width: f32,
    },
    Label {
        at: LogicalPoint,
        text: String,
        color: InkColor,
        font_size_px: u16,
    },
}

/// Untrusted model-reachable desktop ink commands rendered ONLY on the permanently
/// click-through canvas (`ignoresMouseEvents = true`).
///
/// Models cannot forge, dismiss, or alter `HostUiCommand` confirmation prompts or privacy indicators.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(tag = "op", rename_all = "snake_case", deny_unknown_fields)]
pub enum InkCommand {
    DrawText {
        id: String,
        text: String,
        position: LogicalPoint,
        color: InkColor,
        font_size_px: u16,
        ttl_ms: Option<u64>,
    },
    DrawVector {
        id: String,
        bounds: LogicalRect,
        shapes: Vec<VectorShape>,
        ttl_ms: Option<u64>,
    },
    PinChecklist {
        id: String,
        title: String,
        anchor: LogicalPoint,
        items: Vec<ChecklistItem>,
    },
    UpdateChecklistItem {
        checklist_id: String,
        item_id: String,
        checked: bool,
    },
    UpdateScoreboard {
        id: String,
        entries: Vec<ScoreEntry>,
    },
    ClearInk {
        target_id: Option<String>,
    },
}

/// Trusted host-only UI state & native approval panel commands.
/// Never exposed as a model tool or deserialized from model outputs.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(tag = "op", rename_all = "snake_case")]
pub enum HostUiCommand {
    SetOrbState {
        state: OrbVisualState,
        caption: Option<String>,
    },
    /// Rendered on a dedicated native AppKit confirmation panel outside the model's ink WebView.
    /// Resolved ONLY by local physical interaction in the native host — never by voice or model calls.
    PresentNativeConfirmation {
        approval_token: String,
        anchor: LogicalPoint,
        action_summary: String,
        risk_reason: String,
    },
    DismissNativeConfirmation {
        approval_token: String,
    },
}
