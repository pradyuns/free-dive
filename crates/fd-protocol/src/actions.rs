use crate::geometry::LogicalPoint;
use serde::{Deserialize, Serialize};

pub const MAX_BURST_STEPS: usize = 8;
pub const MAX_TYPED_TEXT_CHARS: usize = 2_000;
pub const MAX_WAIT_DURATION_MS: u64 = 5_000;
pub const MAX_DRAG_WAYPOINTS: u16 = 240;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum MouseButton {
    Left,
    Right,
    Middle,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum KeyModifier {
    Cmd,
    Ctrl,
    Alt,
    Shift,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case", deny_unknown_fields)]
pub enum ActionStep {
    Move {
        to: LogicalPoint,
    },
    Click {
        at: LogicalPoint,
        button: MouseButton,
        count: u8,
    },
    Drag {
        from: LogicalPoint,
        to: LogicalPoint,
        interpolation_steps: u16,
    },
    TypeText {
        text: String,
    },
    Shortcut {
        modifiers: Vec<KeyModifier>,
        key: String,
    },
    Scroll {
        at: LogicalPoint,
        delta_x: f64,
        delta_y: f64,
    },
    Wait {
        duration_ms: u64,
    },
}

/// A 1-to-8 step action plan evaluated step-by-step against the safety policy and submitted to
/// the native host's cancellable HID queue (`expected_window_id` is derived by the trusted host).
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct SpeculativeActionBurst {
    pub burst_id: String,
    pub steps: Vec<ActionStep>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum AbortReason {
    PhysicalMouseTakeover,
    PhysicalKeyInterrupt,
    VadBargeIn,
    EscapePressed,
    UnexpectedWindowChange,
    ConfirmationRequired { approval_token: String },
    SafetyBlocked { reason: String },
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct BurstExecutionReport {
    pub burst_id: String,
    pub completed_steps: usize,
    pub aborted: Option<AbortReason>,
}
