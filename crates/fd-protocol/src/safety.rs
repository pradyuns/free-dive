use crate::geometry::LogicalRect;
use serde::{Deserialize, Serialize};

#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum RiskTier {
    /// Positively recognized benign navigation/canvas interaction.
    Green,
    /// Only the step that commits an external or destructive change needs physical approval.
    Yellow,
    /// Password vaults, secure text fields, OS auth prompts, failed target lookup on
    /// protected/unknown context, or credential exfiltration: hard-blocked fail-closed.
    Red,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct SafetyVerdict {
    pub tier: RiskTier,
    pub reason: String,
}

impl SafetyVerdict {
    pub fn max_severity(self, other: Self) -> Self {
        if other.tier > self.tier { other } else { self }
    }
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct MaskRect {
    pub bounds: LogicalRect,
    pub reason: String,
}

/// Evidence returned by the native host for either a hit-tested coordinate or the active focused element.
/// Note: `value_preview` is deliberately omitted so AX text values from fields never leak upstream.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct HitTargetSnapshot {
    /// Host identity for this control and context. Rotate on replacement or navigation.
    pub element_id: u64,
    pub window_id: u64,
    pub owner_pid: i32,
    pub bundle_id: Option<String>,
    pub executable_name: Option<String>,
    pub role: Option<String>,
    pub label: Option<String>,
    pub is_secure_text_field: bool,
    pub is_terminal_host: bool,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct WindowProcessSnapshot {
    pub window_id: u64,
    pub owner_pid: i32,
    pub bundle_id: Option<String>,
    pub executable_name: Option<String>,
    pub app_name: String,
    pub window_title: Option<String>,
    pub active_browser_host: Option<String>,
    pub has_controlling_tty_child: bool,
    pub bounds: LogicalRect,
}

/// Pin the process and its root document for a burst. The host refreshes eligible
/// attached menus, sheets and popovers each step, excluding unrelated documents.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct WindowGroup {
    pub owner_pid: i32,
    pub root_window_id: u64,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct WindowScope {
    pub group: WindowGroup,
    pub window_ids: Vec<u64>,
}

impl WindowScope {
    pub fn contains(&self, target: &HitTargetSnapshot) -> bool {
        self.group.owner_pid == target.owner_pid && self.window_ids.contains(&target.window_id)
    }
}

/// Evidence from the trusted host for this exact step, never a model argument.
/// A commit revision must change if the payload, recipient, amount or selection changes.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ActionEffect {
    Reversible,
    Commit { summary: String, revision: u64 },
    Unknown,
}
