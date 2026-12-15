//! Draft v1 contract probe. Only MockOsDriver can receive actions here.
use fd_driver_mock::MockOsDriver;
use fd_executor::BurstExecutor;
use fd_protocol::{
    actions::{AbortReason, ActionStep, MouseButton, SpeculativeActionBurst},
    driver::OsDriver,
    geometry::{LogicalPoint, LogicalRect},
    overlay::HostUiCommand,
    safety::ActionEffect,
};
use serde::Deserialize;
use std::{
    ffi::c_void,
    sync::{
        Mutex, TryLockError,
        atomic::{AtomicBool, Ordering},
    },
};

const OK: i32 = 0;
const INVALID: i32 = 1;
const STALE: i32 = 2;
const DENIED: i32 = 3;
const CANCELLED: i32 = 4;
const BUSY: i32 = 5;
const INTERNAL: i32 = 6;
const DISPLAY: LogicalRect = LogicalRect::new(0., 0., 1512., 982.);

#[repr(C)]
struct Frame {
    generation: u64,
    frame_id: u64,
    monotonic_ns: u64,
    owner_pid: i32,
    window_id: u64,
    jpeg: *const u8,
    length: usize,
}

#[repr(C)]
struct Effect {
    generation: u64,
    frame_id: u64,
    window_id: u64,
    revision: u64,
    kind: i32,
}

type Decision = extern "C" fn(*mut c_void, Effect) -> i32;

#[derive(Default)]
struct State {
    frame: u64,
    used: bool,
    frame_ns: u64,
    pcm_ns: u64,
    pointer_ns: u64,
}

struct Session {
    generation: u64,
    cancelled: AtomicBool,
    state: Mutex<State>,
}

#[unsafe(no_mangle)]
extern "C" fn fd_mock_open(version: i32, generation: u64) -> *mut Session {
    if version != 1 || generation == 0 {
        return std::ptr::null_mut();
    }
    Box::into_raw(Box::new(Session {
        generation,
        cancelled: AtomicBool::new(false),
        state: Mutex::default(),
    }))
}

#[unsafe(no_mangle)]
extern "C" fn fd_mock_cancel(session: Option<&Session>) {
    if let Some(session) = session {
        session.cancelled.store(true, Ordering::SeqCst);
    }
}

#[unsafe(no_mangle)]
unsafe extern "C" fn fd_mock_close(session: *mut Session) {
    if !session.is_null() {
        // SAFETY: caller joins all users and returns the unique handle once.
        drop(unsafe { Box::from_raw(session) });
    }
}

fn with_state(
    session: Option<&Session>,
    generation: u64,
    f: impl FnOnce(&Session, &mut State) -> i32,
) -> i32 {
    let Some(session) = session else {
        return INVALID;
    };
    std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        let mut state = match session.state.try_lock() {
            Ok(state) => state,
            Err(TryLockError::WouldBlock) => return BUSY,
            Err(TryLockError::Poisoned(_)) => {
                fd_mock_cancel(Some(session));
                return CANCELLED;
            }
        };
        if session.cancelled.load(Ordering::SeqCst) {
            return CANCELLED;
        }
        if generation != session.generation {
            return STALE;
        }
        f(session, &mut state)
    }))
    .unwrap_or_else(|_| {
        fd_mock_cancel(Some(session));
        INTERNAL
    })
}

#[unsafe(no_mangle)]
unsafe extern "C" fn fd_mock_frame(session: Option<&Session>, frame: Frame) -> i32 {
    if let Some(handle) = session
        && frame.generation > handle.generation
    {
        fd_mock_cancel(session);
        return STALE;
    }
    with_state(session, frame.generation, |handle, s| {
        if frame.window_id != 101 || frame.owner_pid != 999 {
            fd_mock_cancel(Some(handle));
            return STALE;
        }
        // No successor could restore the stream, even if validation fails.
        if frame.frame_id == u64::MAX {
            fd_mock_cancel(Some(handle));
            return CANCELLED;
        }
        if frame.frame_id <= s.frame {
            return STALE;
        }
        // A newer observation supersedes the previous image even on validation failure.
        s.used = true;
        s.frame = frame.frame_id;
        if frame.monotonic_ns <= s.frame_ns {
            return STALE;
        }
        if frame.jpeg.is_null() || !(4..=8_388_608).contains(&frame.length) {
            return INVALID;
        }
        // SAFETY: the host lends length readable bytes until return.
        let jpeg = unsafe { std::slice::from_raw_parts(frame.jpeg, frame.length) };
        if !jpeg.starts_with(&[0xff, 0xd8]) || !jpeg.ends_with(&[0xff, 0xd9]) {
            return INVALID;
        }
        s.frame_ns = frame.monotonic_ns;
        s.used = false;
        OK
    })
}

#[unsafe(no_mangle)]
extern "C" fn fd_mock_pcm(
    session: Option<&Session>,
    generation: u64,
    ns: u64,
    samples: *const i16,
    count: usize,
) -> i32 {
    with_state(session, generation, |_, s| {
        if samples.is_null() || !samples.is_aligned() || count != 320 {
            return INVALID;
        }
        if ns <= s.pcm_ns {
            return STALE;
        }
        s.pcm_ns = ns;
        OK
    })
}

#[unsafe(no_mangle)]
extern "C" fn fd_mock_pointer(
    session: Option<&Session>,
    generation: u64,
    ns: u64,
    x: f64,
    y: f64,
) -> i32 {
    with_state(session, generation, |_, s| {
        if !LogicalPoint::new(x, y).is_finite() {
            return INVALID;
        }
        if ns <= s.pointer_ns {
            return STALE;
        }
        s.pointer_ns = ns;
        OK
    })
}

// Keep the probe narrower than ActionStep and reject extra fields at every depth.
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Point {
    x: f64,
    y: f64,
}

#[derive(Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case", deny_unknown_fields)]
enum Tool {
    Click {
        at: Point,
        button: MouseButton,
        count: u8,
    },
}

#[unsafe(no_mangle)]
unsafe extern "C" fn fd_mock_tool(
    session: Option<&Session>,
    generation: u64,
    frame_id: u64,
    json: *const u8,
    length: usize,
    decide: Option<Decision>,
    context: *mut c_void,
) -> i32 {
    with_state(session, generation, |session, s| {
        if frame_id == 0 || frame_id != s.frame || s.used {
            return STALE;
        }
        s.used = true;
        if json.is_null() || !(1..=4096).contains(&length) {
            return INVALID;
        }
        // SAFETY: the host lends length readable bytes until return.
        let input = unsafe { std::slice::from_raw_parts(json, length) };
        let Ok(Tool::Click {
            at,
            button: MouseButton::Left,
            count: 1,
        }) = serde_json::from_slice(input)
        else {
            return INVALID;
        };
        let point = LogicalPoint::new(at.x, at.y);
        if !DISPLAY.contains_half_open(point) {
            return INVALID;
        }
        let driver = MockOsDriver::default();
        *driver.next_hit_label.lock().unwrap() = Some("Send".into());
        let step = ActionStep::Click {
            at: point,
            button: MouseButton::Left,
            count: 1,
        };
        let Ok(target) = driver.hit_test(point) else {
            return INTERNAL;
        };
        let window_id = target.window_id;
        let Ok(ActionEffect::Commit { revision, .. }) = driver.action_effect(&step, &[target])
        else {
            return INTERNAL;
        };
        let mut executor = BurstExecutor::new(&driver, &session.cancelled);
        let burst = SpeculativeActionBurst {
            burst_id: "probe".into(),
            steps: vec![step],
        };
        let report = executor.execute_burst(&burst, "send this message");
        if session.cancelled.load(Ordering::SeqCst) {
            return CANCELLED;
        }
        if report.aborted != Some(AbortReason::ConfirmationRequired) || report.completed_steps != 0
        {
            return INTERNAL;
        }
        let Some(HostUiCommand::PresentNativeConfirmation { approval_token, .. }) =
            driver.host_ui_commands.lock().unwrap().pop()
        else {
            return INTERNAL;
        };
        let approved = decide.is_some_and(|callback| {
            callback(
                context,
                Effect {
                    generation,
                    frame_id,
                    window_id,
                    revision,
                    kind: 1,
                },
            ) == 1
        });
        let result = executor.resolve_confirmation(&approval_token, approved);
        let count = driver.injected_steps.lock().unwrap().len();
        if count == 1 && approved && result.is_ok() {
            return OK;
        }
        if count == 0 && session.cancelled.load(Ordering::SeqCst) {
            return CANCELLED;
        }
        if count == 0 && !approved && result.is_ok() {
            return DENIED;
        }
        INTERNAL
    })
}

#[cfg(test)]
mod tests;
