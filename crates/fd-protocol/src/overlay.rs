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

/// First-class silent visual output primitives inspired by Skydive's desktop ink HUD.
/// Zero chat sidebar and zero TTS replies that talk over the user's microphone.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(tag = "op", rename_all = "snake_case")]
pub enum OverlayCommand {
    SetOrbState {
        state: OrbVisualState,
        caption: Option<String>,
    },
    DrawText {
        id: String,
        text: String,
        position: LogicalPoint,
        ttl_ms: Option<u64>,
    },
    DrawSvg {
        id: String,
        bounds: LogicalRect,
        svg_markup: String,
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
    /// Rendered on a dedicated non-activating micro-panel over `(x, y)` (e.g., Gmail Send)
    /// while the main fullscreen overlay canvas remains permanently `ignoresMouseEvents = true`.
    ShowConfirmPill {
        request_id: String,
        anchor: LogicalPoint,
        action_summary: String,
        risk_reason: String,
    },
    DismissConfirmPill {
        request_id: String,
    },
    ClearOverlay {
        layer_id: Option<String>,
    },
}
