//! Deterministic headless `OsDriver` for CI, unit tests, and parallel model-engine development
//! without requiring macOS Screen Recording or Accessibility TCC grants.

use fd_protocol::actions::{AbortReason, ActionStep};
use fd_protocol::driver::{AppMenuShortcut, CaptureFramePacket, DriverError, OsDriver};
use fd_protocol::geometry::{DisplayMetrics, LogicalPoint, LogicalRect};
use fd_protocol::overlay::OverlayCommand;
use fd_protocol::safety::{HitTargetSnapshot, MaskRect, WindowProcessSnapshot};
use std::sync::Mutex;

#[derive(Default)]
pub struct MockOsDriver {
    pub injected_steps: Mutex<Vec<ActionStep>>,
    pub overlay_commands: Mutex<Vec<OverlayCommand>>,
    pub next_tripwire: Mutex<Option<AbortReason>>,
    pub next_hit_label: Mutex<Option<String>>,
}

impl OsDriver for MockOsDriver {
    fn capture_frame(
        &self,
        _fovea_center: Option<LogicalPoint>,
        pre_capture_masks: &[MaskRect],
    ) -> Result<CaptureFramePacket, DriverError> {
        Ok(CaptureFramePacket {
            frame_id: 1,
            monotonic_ns: 1_000_000,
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
            applied_masks: pre_capture_masks.to_vec(),
        })
    }

    fn send_overlay(&self, command: OverlayCommand) -> Result<(), DriverError> {
        self.overlay_commands.lock().unwrap().push(command);
        Ok(())
    }

    fn inject_step(&self, step: &ActionStep) -> Result<(), DriverError> {
        self.injected_steps.lock().unwrap().push(step.clone());
        Ok(())
    }

    fn poll_tripwire(&self, _expected_window_id: Option<u64>) -> Option<AbortReason> {
        self.next_tripwire.lock().unwrap().clone()
    }

    fn hit_test(&self, _point: LogicalPoint) -> Result<HitTargetSnapshot, DriverError> {
        Ok(HitTargetSnapshot {
            owner_pid: 999,
            bundle_id: Some("com.google.Chrome".into()),
            role: Some("AXButton".into()),
            label: self.next_hit_label.lock().unwrap().clone(),
            value_preview: None,
            is_terminal_host: false,
        })
    }

    fn active_app_shortcuts(&self) -> Result<Vec<AppMenuShortcut>, DriverError> {
        Ok(vec![AppMenuShortcut {
            menu_path: "Edit > Undo".into(),
            title: "Undo".into(),
            modifiers: vec!["cmd".into()],
            key: "z".into(),
        }])
    }

    fn visible_windows(&self) -> Result<Vec<WindowProcessSnapshot>, DriverError> {
        Ok(vec![])
    }
}
