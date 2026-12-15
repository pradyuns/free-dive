//! Deterministic headless `OsDriver` for CI and fail-closed safety/protocol unit tests
//! without requiring macOS Screen Recording or Accessibility TCC grants.

use fd_protocol::actions::{AbortReason, ActionStep, KeyModifier, ShortcutKey};
use fd_protocol::driver::{AppMenuShortcut, CaptureFramePacket, DriverError, OsDriver};
use fd_protocol::geometry::{DisplayMetrics, LogicalPoint, LogicalRect};
use fd_protocol::overlay::{HostUiCommand, InkCommand};
use fd_protocol::safety::{
    ActionEffect, HitTargetSnapshot, MaskRect, WindowGroup, WindowProcessSnapshot, WindowScope,
};
use std::sync::Mutex;

pub struct MockOsDriver {
    pub effect_override: Mutex<Option<ActionEffect>>,
    pub attached_windows: Mutex<Vec<u64>>,
    pub hit_overrides: Mutex<Vec<(LogicalPoint, HitTargetSnapshot)>>,
    pub active_window_id: Mutex<u64>,
    pub injected_steps: Mutex<Vec<ActionStep>>,
    pub ink_commands: Mutex<Vec<InkCommand>>,
    pub host_ui_commands: Mutex<Vec<HostUiCommand>>,
    pub next_tripwire: Mutex<Option<AbortReason>>,
    pub next_hit_label: Mutex<Option<String>>,
    pub next_is_secure_field: Mutex<bool>,
    pub fail_next_hit_test: Mutex<bool>,
}

impl Default for MockOsDriver {
    fn default() -> Self {
        Self {
            effect_override: Mutex::new(None),
            attached_windows: Mutex::new(Vec::new()),
            hit_overrides: Mutex::new(Vec::new()),
            active_window_id: Mutex::new(101),
            injected_steps: Mutex::new(Vec::new()),
            ink_commands: Mutex::new(Vec::new()),
            host_ui_commands: Mutex::new(Vec::new()),
            next_tripwire: Mutex::new(None),
            next_hit_label: Mutex::new(None),
            next_is_secure_field: Mutex::new(false),
            fail_next_hit_test: Mutex::new(false),
        }
    }
}

impl OsDriver for MockOsDriver {
    fn capture_frame(
        &self,
        _fovea_center: Option<LogicalPoint>,
        opaque_masks: &[MaskRect],
    ) -> Result<CaptureFramePacket, DriverError> {
        Ok(CaptureFramePacket {
            frame_id: 1,
            monotonic_ns: 1_000_000,
            policy_generation: 1,
            display: DisplayMetrics {
                display_id: 1,
                bounds: LogicalRect::new(0.0, 0.0, 1512.0, 982.0),
                backing_scale_x: 2.0,
                backing_scale_y: 2.0,
                primary_display_height: 982.0,
            },
            overview_jpeg: vec![0xFF, 0xD8, 0xFF, 0xD9],
            fovea_crop_jpeg: None,
            fovea_bounds: None,
            applied_opaque_masks: opaque_masks.to_vec(),
        })
    }

    fn send_ink(&self, command: InkCommand) -> Result<(), DriverError> {
        self.ink_commands.lock().unwrap().push(command);
        Ok(())
    }

    fn send_host_ui(&self, command: HostUiCommand) -> Result<(), DriverError> {
        self.host_ui_commands.lock().unwrap().push(command);
        Ok(())
    }

    // Simulated app semantics for the smoke runner and policy tests only.
    // A native host must inspect the actual command binding and document state.
    fn action_effect(
        &self,
        step: &ActionStep,
        targets: &[HitTargetSnapshot],
    ) -> Result<ActionEffect, DriverError> {
        use ActionEffect::{Reversible, Unknown};
        use ShortcutKey::*;
        if let Some(effect) = self.effect_override.lock().unwrap().clone() {
            return Ok(effect);
        }
        if matches!(
            step,
            ActionStep::Wait { .. } | ActionStep::Move { .. } | ActionStep::Scroll { .. }
        ) {
            return Ok(Reversible);
        }
        if targets.iter().any(|t| t.is_terminal_host) {
            return Ok(Unknown);
        }
        let target = targets
            .last()
            .ok_or_else(|| DriverError::TargetUnavailable("No target".into()))?;
        let editing = matches!(
            target.role.as_deref(),
            Some("AXTextField" | "AXTextArea" | "AXSearchField")
        );
        let commit = |summary: &str| ActionEffect::Commit {
            summary: summary.into(),
            revision: 1,
        };
        let activate = || match target
            .label
            .as_deref()
            .unwrap_or("")
            .to_ascii_lowercase()
            .as_str()
        {
            _ if editing => Reversible,
            "send" | "send email" | "send message" | "send (cmd+enter)" => {
                commit("Send this message")
            }
            "pay" | "pay now" | "place order" | "buy now" => commit("Confirm payment"),
            "delete" | "delete permanently" | "move to trash" => commit("Delete the selection"),
            "publish" | "post" => commit("Publish this content"),
            "compose" | "checkout" | "review order" | "payment method" | "delete..." | "zoom"
            | "cancel" | "search" => Reversible,
            _ => Unknown,
        };
        Ok(match step {
            ActionStep::Click { .. } | ActionStep::Drag { .. } => activate(),
            ActionStep::TypeText { .. } if editing => Reversible,
            ActionStep::Shortcut { modifiers, key } => match (modifiers.as_slice(), key) {
                ([], Tab | Escape | ArrowLeft | ArrowRight | ArrowUp | ArrowDown)
                | ([KeyModifier::Shift], Tab)
                | ([KeyModifier::Cmd], ArrowLeft | ArrowRight | ArrowUp | ArrowDown | F | Z) => {
                    Reversible
                }
                ([], Delete | ForwardDelete | Backspace) if editing => Reversible,
                ([KeyModifier::Cmd], A | B | I | U | C | V | X) if editing => Reversible,
                ([KeyModifier::Cmd], Enter | KeypadEnter) => commit("Send this message"),
                ([], Enter | KeypadEnter) if editing => match target.role.as_deref() {
                    Some("AXSearchField") => Reversible,
                    _ if target.label.as_deref() == Some("Chat") => commit("Send this message"),
                    _ => Unknown,
                },
                ([], Enter | KeypadEnter | Space) => activate(),
                _ => Unknown,
            },
            _ => Unknown,
        })
    }

    fn execute_authorized_step(
        &self,
        step: &ActionStep,
        group: WindowGroup,
        targets: &[HitTargetSnapshot],
        effect: &ActionEffect,
    ) -> Result<(), DriverError> {
        let scope = self.window_scope()?;
        if scope.group != group || targets.iter().any(|t| !scope.contains(t)) {
            return Err(DriverError::Aborted(AbortReason::UnexpectedWindowChange));
        }
        let same_targets = match step {
            ActionStep::Wait { .. } => targets.is_empty(),
            ActionStep::Move { to: at }
            | ActionStep::Click { at, .. }
            | ActionStep::Scroll { at, .. } => targets == [self.hit_test(*at)?],
            ActionStep::TypeText { .. } | ActionStep::Shortcut { .. } => {
                targets == [self.focused_target()?]
            }
            ActionStep::Drag { from, to, .. } => {
                targets == [self.hit_test(*from)?, self.hit_test(*to)?]
            }
        };
        if !same_targets || &self.action_effect(step, targets)? != effect {
            return Err(DriverError::TargetUnavailable(
                "Target changed before dispatch".into(),
            ));
        }
        self.injected_steps.lock().unwrap().push(step.clone());
        Ok(())
    }

    fn poll_tripwire(&self, group: WindowGroup) -> Option<AbortReason> {
        if !self.window_scope().is_ok_and(|scope| scope.group == group) {
            return Some(AbortReason::UnexpectedWindowChange);
        }
        self.next_tripwire.lock().unwrap().clone()
    }

    fn hit_test(&self, point: LogicalPoint) -> Result<HitTargetSnapshot, DriverError> {
        let mut fail = self.fail_next_hit_test.lock().unwrap();
        if *fail {
            *fail = false;
            return Err(DriverError::TargetUnavailable(
                "simulated AX timeout".into(),
            ));
        }
        if let Some((_, target)) = self
            .hit_overrides
            .lock()
            .unwrap()
            .iter()
            .find(|(p, _)| *p == point)
        {
            return Ok(target.clone());
        }
        Ok(HitTargetSnapshot {
            element_id: 1,
            window_id: *self.active_window_id.lock().unwrap(),
            owner_pid: 999,
            bundle_id: Some("com.google.Chrome".into()),
            executable_name: Some("Google Chrome".into()),
            role: Some("AXButton".into()),
            label: self.next_hit_label.lock().unwrap().clone(),
            is_secure_text_field: *self.next_is_secure_field.lock().unwrap(),
            is_terminal_host: false,
        })
    }

    fn focused_target(&self) -> Result<HitTargetSnapshot, DriverError> {
        self.hit_test(LogicalPoint::new(0.0, 0.0))
    }

    fn active_app_shortcuts(&self) -> Result<Vec<AppMenuShortcut>, DriverError> {
        Ok(vec![AppMenuShortcut {
            menu_path: "Edit > Undo".into(),
            title: "Undo".into(),
            modifiers: vec!["cmd".into()],
            key: "z".into(),
        }])
    }

    fn window_scope(&self) -> Result<WindowScope, DriverError> {
        let root_window_id = *self.active_window_id.lock().unwrap();
        let mut window_ids = self.attached_windows.lock().unwrap().clone();
        window_ids.push(root_window_id);
        Ok(WindowScope {
            group: WindowGroup {
                owner_pid: 999,
                root_window_id,
            },
            window_ids,
        })
    }

    fn visible_windows(&self) -> Result<Vec<WindowProcessSnapshot>, DriverError> {
        Ok(vec![])
    }
}
