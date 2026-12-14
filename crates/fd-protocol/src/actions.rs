use crate::geometry::LogicalPoint;
use serde::{Deserialize, Serialize};

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum MouseButton {
    Left,
    Right,
    Middle,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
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
        modifiers: Vec<String>,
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

/// A 3-to-8 step speculative burst executed locally at `5-15 ms/step` with `<1 ms` hardware tripwires.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct SpeculativeActionBurst {
    pub burst_id: String,
    pub expected_window_id: Option<u64>,
    pub inter_step_delay_ms: u64,
    pub steps: Vec<ActionStep>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum AbortReason {
    PhysicalMouseTakeover,
    VadBargeIn,
    EscapePressed,
    UnexpectedWindowChange,
    ConfirmationRequired { request_id: String },
    SafetyBlocked { reason: String },
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct BurstExecutionReport {
    pub burst_id: String,
    pub completed_steps: usize,
    pub aborted: Option<AbortReason>,
}
