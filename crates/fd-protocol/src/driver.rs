use crate::actions::{ActionStep, AbortReason};
use crate::geometry::{DisplayMetrics, LogicalPoint, LogicalRect};
use crate::overlay::OverlayCommand;
use crate::safety::{HitTargetSnapshot, MaskRect, WindowProcessSnapshot};
use serde::{Deserialize, Serialize};
use thiserror::Error;

#[derive(Debug, Error)]
pub enum DriverError {
    #[error("permission denied: {0}")]
    PermissionDenied(String),
    #[error("hit-test refused on own process PID {0}")]
    SelfProcessHitTestRefused(i32),
    #[error("driver IPC error: {0}")]
    Ipc(String),
    #[error("action aborted: {0:?}")]
    Aborted(AbortReason),
}

/// Dual-resolution vision packet: fast `<= 1024px` peripheral overview + `1:1` Retina foveal crop.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct CaptureFramePacket {
    pub frame_id: u64,
    pub monotonic_ns: u64,
    pub display: DisplayMetrics,
    pub overview_jpeg: Vec<u8>,
    pub fovea_crop_jpeg: Option<Vec<u8>>,
    pub fovea_bounds: Option<LogicalRect>,
    pub applied_masks: Vec<MaskRect>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct AppMenuShortcut {
    pub menu_path: String,
    pub title: String,
    pub modifiers: Vec<String>,
    pub key: String,
}

/// Clean 5-capability OS boundary (~15% per-OS host, ~85% shared Rust engine).
pub trait OsDriver: Send + Sync {
    /// 1. Capture next masked peripheral + foveal frame packet.
    fn capture_frame(
        &self,
        fovea_center: Option<LogicalPoint>,
        pre_capture_masks: &[MaskRect],
    ) -> Result<CaptureFramePacket, DriverError>;

    /// 2. Dispatch command to the capture-invisible (`sharingType = .none`) 3-panel overlay.
    fn send_overlay(&self, command: OverlayCommand) -> Result<(), DriverError>;

    /// 3. Inject a single HID action step and poll instant kill-switch state.
    fn inject_step(&self, step: &ActionStep) -> Result<(), DriverError>;
    fn poll_tripwire(&self, expected_window_id: Option<u64>) -> Option<AbortReason>;

    /// 4. `<1 ms` / bounded-timeout UI hit-test and active-app menu shortcut crawl.
    fn hit_test(&self, point: LogicalPoint) -> Result<HitTargetSnapshot, DriverError>;
    fn active_app_shortcuts(&self) -> Result<Vec<AppMenuShortcut>, DriverError>;

    /// 5. Visible window, browser host, and TTY terminal process metadata.
    fn visible_windows(&self) -> Result<Vec<WindowProcessSnapshot>, DriverError>;
}

/// JSON-RPC / UDS messages exchanged between `fd-daemon` (Rust) and `FreeDiveMacHost` (Swift).
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum HostRequest {
    Ping,
    Overlay { command: OverlayCommand },
    InjectStep { step: ActionStep },
    HitTest { point: LogicalPoint },
    ListWindows,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum HostEvent {
    Pong { host_pid: i32 },
    CursorSample { monotonic_ns: u64, point: LogicalPoint, is_physical: bool },
    KillSwitchTriggered { reason: AbortReason },
    ConfirmPillResolved { request_id: String, approved: bool },
}
