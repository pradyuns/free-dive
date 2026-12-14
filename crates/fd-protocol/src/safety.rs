use crate::geometry::LogicalRect;
use serde::{Deserialize, Serialize};

#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum RiskTier {
    /// Canvas strokes, navigation, benign edits: execute at 0 ms gate delay.
    Green,
    /// External sink / destructive (`Send`, `Delete`, `Publish`, Terminal exec): freeze & show Hover-Confirm Pill.
    Yellow,
    /// Password vaults, OS TCC/Auth prompts, credential reveal: hard-block client-side.
    Red,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct SafetyVerdict {
    pub tier: RiskTier,
    pub reason: String,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct MaskRect {
    pub bounds: LogicalRect,
    pub reason: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct HitTargetSnapshot {
    pub owner_pid: i32,
    pub bundle_id: Option<String>,
    pub role: Option<String>,
    pub label: Option<String>,
    pub value_preview: Option<String>,
    pub is_terminal_host: bool,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct WindowProcessSnapshot {
    pub window_id: u64,
    pub owner_pid: i32,
    pub bundle_id: Option<String>,
    pub app_name: String,
    pub window_title: Option<String>,
    pub active_browser_host: Option<String>,
    pub has_controlling_tty_child: bool,
    pub bounds: LogicalRect,
}
