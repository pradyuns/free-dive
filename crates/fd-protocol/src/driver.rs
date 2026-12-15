use crate::actions::{AbortReason, ActionStep};
use crate::geometry::{DisplayMetrics, LogicalPoint, LogicalRect};
use crate::overlay::{HostUiCommand, InkCommand};
use crate::safety::{HitTargetSnapshot, MaskRect, WindowProcessSnapshot};
use serde::{Deserialize, Serialize};
use thiserror::Error;

#[derive(Debug, Error)]
pub enum DriverError {
    #[error("permission denied: {0}")]
    PermissionDenied(String),
    #[error("hit-test refused on own process PID {0}")]
    SelfProcessHitTestRefused(i32),
    #[error("target resolution timed out or unavailable: {0}")]
    TargetUnavailable(String),
    #[error("bridge error: {0}")]
    Bridge(String),
    #[error("action aborted: {0:?}")]
    Aborted(AbortReason),
}

/// Dual-resolution vision packet: peripheral overview + `1:1` Retina foveal crop.
///
/// Self-capture exclusion (`free-dive`'s own overlay panels) uses `SCContentFilter` so the
/// desktop behind transparent ink remains visible, whereas third-party protected windows
/// (`1Password`, banking tabs, `.env` editors) use opaque `applied_opaque_masks` so windows
/// occluded behind them are not exposed and the model does not click through an invisible vault.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct CaptureFramePacket {
    pub frame_id: u64,
    pub monotonic_ns: u64,
    pub policy_generation: u64,
    pub display: DisplayMetrics,
    pub overview_jpeg: Vec<u8>,
    pub fovea_crop_jpeg: Option<Vec<u8>>,
    pub fovea_bounds: Option<LogicalRect>,
    pub applied_opaque_masks: Vec<MaskRect>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct AppMenuShortcut {
    pub menu_path: String,
    pub title: String,
    pub modifiers: Vec<String>,
    pub key: String,
}

/// Native OS host boundary linked in-process via C-ABI on macOS (`FreeDive.app` <-> `libfd_core.a`)
/// in both development and release, and mocked deterministically via `MockOsDriver` in tests.
pub trait OsDriver: Send + Sync {
    /// 1. Capture next redacted peripheral + foveal frame packet.
    /// Own overlay panels are omitted via `SCContentFilter`; `opaque_masks` paint solid blackout
    /// rectangles over sensitive windows/fields in capture-buffer pixels prior to encoding.
    fn capture_frame(
        &self,
        fovea_center: Option<LogicalPoint>,
        opaque_masks: &[MaskRect],
    ) -> Result<CaptureFramePacket, DriverError>;

    /// 2a. Render untrusted model ink onto the permanently click-through canvas.
    fn send_ink(&self, command: InkCommand) -> Result<(), DriverError>;

    /// 2b. Render trusted host-only orb state or native physical confirmation prompt.
    fn send_host_ui(&self, command: HostUiCommand) -> Result<(), DriverError>;

    /// 3. Submit an already safety-authorized step to the native host's cancellable HID queue.
    fn execute_authorized_step(
        &self,
        step: &ActionStep,
        expected_window_id: u64,
    ) -> Result<(), DriverError>;

    /// Poll immediate cancellation / window-change state from the native host.
    fn poll_tripwire(&self, expected_window_id: u64) -> Option<AbortReason>;

    /// 4. Coordinate hit-test, active focused target lookup (for typing/shortcuts), and menu crawl.
    fn hit_test(&self, point: LogicalPoint) -> Result<HitTargetSnapshot, DriverError>;
    fn focused_target(&self) -> Result<HitTargetSnapshot, DriverError>;
    fn active_app_shortcuts(&self) -> Result<Vec<AppMenuShortcut>, DriverError>;

    /// 5. Frontmost window ID and visible window/process metadata.
    fn frontmost_window_id(&self) -> Result<u64, DriverError>;
    fn visible_windows(&self) -> Result<Vec<WindowProcessSnapshot>, DriverError>;
}
