//! Headless mock test harness exercising the portable Rust safety, memory, and tool contracts.
//! (Production macOS runtime links the Rust core into the signed `FreeDive.app` Swift host via C-ABI.)

use fd_daemon::{bench, prefill, realtime};

use fd_driver_mock::MockOsDriver;
use fd_executor::BurstExecutor;
use fd_memory::FourTierMemory;
use fd_models::desktop_tool_declarations;
use fd_protocol::actions::{AbortReason, ActionStep, MouseButton, SpeculativeActionBurst};
use fd_protocol::driver::OsDriver;
use fd_protocol::geometry::LogicalPoint;
use fd_protocol::overlay::{HostUiCommand, OrbVisualState};
use fd_safety::compute_opaque_redaction_masks;
use std::sync::atomic::AtomicBool;
use tracing::info;

#[tokio::main]
async fn main() {
    tracing_subscriber::fmt().with_env_filter("info").init();
    let args: Vec<String> = std::env::args().skip(1).collect();
    if args.first().is_some_and(|a| a == "prefill") {
        if let Err(e) = prefill::cli(&args[1..]).await {
            eprintln!("prefill: {e}");
            std::process::exit(1);
        }
        return;
    }
    if args.first().map(String::as_str) == Some("realtime") {
        if let Err(e) = realtime::cli(args[1..].to_vec()).await {
            eprintln!("realtime: {e}");
            std::process::exit(1);
        }
        return;
    }

    let driver = MockOsDriver::default();
    let mut memory = FourTierMemory::default();
    let session = memory.begin_session();
    let vad_barge_in = AtomicBool::new(false);

    driver
        .send_host_ui(HostUiCommand::SetOrbState {
            state: OrbVisualState::Listening,
            caption: None,
        })
        .expect("host orb init");

    let windows = driver.visible_windows().expect("list windows");
    let masks = compute_opaque_redaction_masks(&windows);
    let frame = driver
        .capture_frame(Some(LogicalPoint::new(420.0, 300.0)), &masks)
        .expect("capture frame");
    let policy_generation = frame.policy_generation;
    memory
        .push_hot_frame(session, frame, true)
        .expect("store smoke frame");

    // Simulate Gmail Send confirmation gate halting injection before any HID click fires.
    *driver.next_hit_label.lock().unwrap() = Some("Send".into());
    let burst = SpeculativeActionBurst {
        burst_id: "smoke-gmail-send".into(),
        steps: vec![ActionStep::Click {
            at: LogicalPoint::new(420.0, 300.0),
            button: MouseButton::Left,
            count: 1,
        }],
    };

    let mut executor = BurstExecutor::new(&driver, &vad_barge_in);
    let report = executor.execute_burst(&burst, "send email");
    assert_eq!(report.completed_steps, 0);
    assert!(driver.injected_steps.lock().unwrap().is_empty());
    assert!(matches!(
        report.aborted,
        Some(AbortReason::ConfirmationRequired)
    ));

    let tools = desktop_tool_declarations();
    info!(
        hot_frames = memory
            .hot_frames(session, policy_generation)
            .expect("read smoke frames")
            .len(),
        registered_tools = tools.as_array().map(Vec::len).unwrap_or(0),
        "free-dive headless mock harness smoke check passed"
    );

    let mock = bench::summarize(&bench::run_mock(0..20, 3));
    assert_eq!(mock.first_try_successes, mock.steps);
    println!("mock benchmark, 20 runs x 3 steps\n{mock}");
    let fixture = bench::parse_jsonl(include_str!("../fixtures/failed_step_and_approval.jsonl"))
        .expect("fixture parses");
    println!(
        "fixture replay, one failed step and one approval wait\n{}",
        bench::summarize(&fixture)
    );
}
