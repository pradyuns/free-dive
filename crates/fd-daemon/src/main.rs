use fd_driver_mock::MockOsDriver;
use fd_executor::BurstExecutor;
use fd_memory::FourTierMemory;
use fd_models::desktop_tool_declarations;
use fd_protocol::actions::{AbortReason, ActionStep, MouseButton, SpeculativeActionBurst};
use fd_protocol::driver::OsDriver;
use fd_protocol::geometry::LogicalPoint;
use fd_protocol::overlay::{OrbVisualState, OverlayCommand};
use fd_safety::compute_pre_capture_masks;
use std::sync::atomic::AtomicBool;
use tracing::info;

#[tokio::main]
async fn main() {
    tracing_subscriber::fmt()
        .with_env_filter("info")
        .init();

    let driver = MockOsDriver::default();
    let mut memory = FourTierMemory::default();
    let vad_barge_in = AtomicBool::new(false);

    driver
        .send_overlay(OverlayCommand::SetOrbState {
            state: OrbVisualState::Listening,
            caption: None,
        })
        .expect("overlay init");

    let windows = driver.visible_windows().expect("list windows");
    let masks = compute_pre_capture_masks(&windows);
    let frame = driver
        .capture_frame(Some(LogicalPoint::new(420.0, 300.0)), &masks)
        .expect("capture frame");
    memory.push_hot_frame(frame, true);

    // Simulate Gmail Send hover-confirm interception on a speculative burst.
    *driver.next_hit_label.lock().unwrap() = Some("Send".into());
    let burst = SpeculativeActionBurst {
        burst_id: "smoke-gmail-send".into(),
        expected_window_id: None,
        inter_step_delay_ms: 0,
        steps: vec![ActionStep::Click {
            at: LogicalPoint::new(420.0, 300.0),
            button: MouseButton::Left,
            count: 1,
        }],
    };

    let executor = BurstExecutor::new(&driver, &vad_barge_in);
    let report = executor.execute_burst(&burst, "send email");
    assert!(matches!(
        report.aborted,
        Some(AbortReason::ConfirmationRequired { .. })
    ));

    let tools = desktop_tool_declarations();
    info!(
        hot_frames = memory.hot_frames().len(),
        registered_tools = tools.as_array().map(Vec::len).unwrap_or(0),
        "free-dive portable Rust daemon smoke check passed"
    );
}
