//! Deterministic headless `OsDriver` for CI and fail-closed safety/protocol unit tests
//! without requiring macOS Screen Recording or Accessibility TCC grants.

use fd_protocol::actions::{AbortReason, ActionStep};
use fd_protocol::driver::{AppMenuShortcut, CaptureFramePacket, DriverError, OsDriver};
use fd_protocol::geometry::{DisplayMetrics, LogicalPoint, LogicalRect};
use fd_protocol::overlay::{HostUiCommand, InkCommand};
use fd_protocol::safety::{HitTargetSnapshot, MaskRect, WindowProcessSnapshot};
use std::sync::Mutex;

pub struct MockOsDriver {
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

    fn execute_authorized_step(
        &self,
        step: &ActionStep,
        expected_window_id: u64,
    ) -> Result<(), DriverError> {
        let current = *self.active_window_id.lock().unwrap();
        if current != expected_window_id {
            return Err(DriverError::Aborted(AbortReason::UnexpectedWindowChange));
        }
        self.injected_steps.lock().unwrap().push(step.clone());
        Ok(())
    }

    fn poll_tripwire(&self, expected_window_id: u64) -> Option<AbortReason> {
        if *self.active_window_id.lock().unwrap() != expected_window_id {
            return Some(AbortReason::UnexpectedWindowChange);
        }
        self.next_tripwire.lock().unwrap().clone()
    }

    fn hit_test(&self, _point: LogicalPoint) -> Result<HitTargetSnapshot, DriverError> {
        let mut fail = self.fail_next_hit_test.lock().unwrap();
        if *fail {
            *fail = false;
            return Err(DriverError::TargetUnavailable("simulated AX timeout".into()));
        }
        Ok(HitTargetSnapshot {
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

    fn frontmost_window_id(&self) -> Result<u64, DriverError> {
        Ok(*self.active_window_id.lock().unwrap())
    }

    fn visible_windows(&self) -> Result<Vec<WindowProcessSnapshot>, DriverError> {
        Ok(vec![])
    }
}
