use super::*;
use std::ptr;

const JPEG: &[u8] = &[255, 216, 255, 217];
const CLICK: &[u8] = br#"{"kind":"click","at":{"x":42,"y":12},"button":"left","count":1}"#;

fn open() -> Box<Session> {
    // SAFETY: take sole ownership of a successful open for the test lifetime.
    unsafe { Box::from_raw(fd_mock_open(1, 7)) }
}

fn frame(id: u64) -> Frame {
    Frame {
        generation: 7,
        frame_id: id,
        monotonic_ns: id,
        owner_pid: 999,
        window_id: 101,
        jpeg: JPEG.as_ptr(),
        length: JPEG.len(),
    }
}

fn submit(session: &Session, id: u64) -> i32 {
    // SAFETY: static JSON, no callback or context.
    unsafe {
        fd_mock_tool(
            Some(session),
            7,
            id,
            CLICK.as_ptr(),
            CLICK.len(),
            None,
            ptr::null_mut(),
        )
    }
}

#[test]
fn stale_policy_cannot_exhaust_the_active_generation() {
    let session = open();
    let handle = Some(session.as_ref());
    // SAFETY: both frames borrow the static JPEG.
    unsafe {
        assert_eq!(fd_mock_frame(handle, frame(u64::MAX - 1)), OK);
        let old = Frame {
            generation: 6,
            ..frame(u64::MAX)
        };
        assert_eq!(fd_mock_frame(handle, old), STALE);
    }
    assert_eq!(submit(&session, u64::MAX - 1), DENIED);
}

#[test]
fn tool_cannot_use_a_frame_rejected_for_a_stale_timestamp() {
    let session = open();
    let handle = Some(session.as_ref());
    let stale = Frame {
        monotonic_ns: 1,
        ..frame(2)
    };
    // SAFETY: both frames borrow the static JPEG.
    unsafe {
        assert_eq!(fd_mock_frame(handle, frame(1)), OK);
        assert_eq!(fd_mock_frame(handle, stale), STALE);
    }
    assert_eq!(submit(&session, 2), STALE);
}

#[test]
fn bad_jpeg_markers_allow_recovery_with_a_newer_frame() {
    for bytes in [[0, 0, 255, 217], [255, 216, 0, 0]] {
        let session = open();
        let handle = Some(session.as_ref());
        let bad = Frame {
            jpeg: bytes.as_ptr(),
            length: bytes.len(),
            ..frame(2)
        };
        // SAFETY: bytes and the static JPEG remain readable throughout the calls.
        unsafe {
            assert_eq!(fd_mock_frame(handle, frame(1)), OK);
            assert_eq!(fd_mock_frame(handle, bad), INVALID);
            assert_eq!(submit(&session, 2), STALE);
            assert_eq!(fd_mock_frame(handle, frame(3)), OK);
        }
        assert_eq!(submit(&session, 3), DENIED);
    }
}

#[test]
fn malformed_buffers_revoke_without_ending_the_session() {
    let session = open();
    let handle = Some(session.as_ref());
    let samples = [0i16; 321];
    let unaligned = samples.as_ptr().wrapping_byte_add(1);
    assert_eq!(fd_mock_pcm(handle, 7, 1, unaligned, 320), INVALID);
    assert_eq!(fd_mock_pcm(handle, 7, 1, ptr::null(), 320), INVALID);
    assert_eq!(fd_mock_pcm(handle, 7, 1, samples.as_ptr(), 320), OK);

    for (id, data, length) in [
        (1, ptr::null(), 4),
        (3, JPEG.as_ptr(), usize::MAX),
        (5, JPEG.as_ptr(), 1),
    ] {
        // SAFETY: static buffers; invalid envelopes must be rejected before slicing.
        unsafe {
            assert_eq!(fd_mock_frame(handle, frame(id)), OK);
            let bad = Frame {
                jpeg: data,
                length,
                ..frame(id + 1)
            };
            assert_eq!(fd_mock_frame(handle, bad), INVALID);
            assert_eq!(submit(&session, id), STALE);
            assert_eq!(fd_mock_frame(handle, frame(id + 1)), STALE);
        }
    }
    for (id, data, length) in [
        (7, ptr::null(), 1),
        (8, CLICK.as_ptr(), usize::MAX),
        (9, JPEG.as_ptr(), JPEG.len()),
    ] {
        // SAFETY: same envelope checks as above; JPEG is invalid UTF-8.
        unsafe {
            assert_eq!(fd_mock_frame(handle, frame(id)), OK);
            assert_eq!(
                fd_mock_tool(handle, 7, id, data, length, None, ptr::null_mut()),
                INVALID
            );
            assert_eq!(submit(&session, id), STALE);
        }
    }
}

#[test]
fn cancellation_from_another_thread_beats_approval() {
    extern "C" fn decide(context: *mut c_void, _: Effect) -> i32 {
        // SAFETY: synchronous callback, and the worker joins before we return.
        let session = unsafe { &*context.cast::<Session>() };
        std::thread::scope(|scope| {
            scope.spawn(|| fd_mock_cancel(Some(session)));
        });
        1
    }

    let session = open();
    let handle = Some(session.as_ref());
    let context = ptr::from_ref(session.as_ref()).cast_mut().cast();
    // SAFETY: static input and session live through the callback.
    unsafe {
        assert_eq!(fd_mock_frame(handle, frame(1)), OK);
        assert_eq!(
            fd_mock_tool(
                handle,
                7,
                1,
                CLICK.as_ptr(),
                CLICK.len(),
                Some(decide),
                context
            ),
            CANCELLED
        );
    }
    assert_eq!(fd_mock_pointer(handle, 7, 1, 0., 0.), CANCELLED);
}

#[test]
fn panic_leaves_session_cancelled_instead_of_busy() {
    let session = open();
    let handle = Some(session.as_ref());
    assert_eq!(with_state(handle, 7, |_, _| panic!("test panic")), INTERNAL);
    assert_eq!(fd_mock_pointer(handle, 7, 1, 0., 0.), CANCELLED);
}
