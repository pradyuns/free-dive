//! Simulated long session: a fake clock, synthetic frames and a mock provider rollover stand in
//! for the live Mac scenario suite, so the run is deterministic and takes no wall-clock minutes.

use fd_memory::{ActionOutcome, ContextError, FourTierMemory, ToolKind, WarmLedgerEntry};
use fd_protocol::driver::CaptureFramePacket;
use fd_protocol::geometry::{DisplayMetrics, LogicalRect};
use std::time::{Duration, Instant};

const TICK_MS: u64 = 500; // 2 fps capture
const SESSION_MS: u64 = 12 * 60 * 1000;
const ROLLOVER_AT_MS: [u64; 2] = [5 * 60 * 1000, 10 * 60 * 1000];
const PRIVACY_CHANGE_AT_MS: u64 = 7 * 60 * 1000;

const HOT_FRAMES: usize = 4;
const HOT_BYTES: usize = 512 * 1024;
const WARM_ENTRIES: usize = 64;
const WARM_BYTES: usize = 8 * 1024;
const VAULT_KEYFRAMES: usize = 40;
const VAULT_BYTES: usize = 2 * 1024 * 1024;
const COLD_BYTES: usize = 4 * 1024;
const GOAL: &str = "color-grade the interview clip and export it";
const GOAL_BYTES: usize = 256;
const BYTE_CAP: usize = HOT_BYTES + WARM_BYTES + VAULT_BYTES + COLD_BYTES + GOAL.len();

/// Mock realtime provider whose connection drops and must be reseeded from memory.
#[derive(Default)]
struct MockProvider {
    seeded_contexts: Vec<String>,
}

impl MockProvider {
    fn reconnect(&mut self, context: String) {
        self.seeded_contexts.push(context);
    }
}

fn frame(frame_id: u64, now_ms: u64, policy_generation: u64, seed: &mut u64) -> CaptureFramePacket {
    // Deterministic LCG so frame sizes vary like real JPEGs but every run is identical.
    *seed = seed
        .wrapping_mul(6364136223846793005)
        .wrapping_add(1442695040888963407);
    let overview = 60 * 1024 + (*seed >> 33) as usize % (120 * 1024);
    CaptureFramePacket {
        frame_id,
        monotonic_ns: now_ms * 1_000_000,
        policy_generation,
        display: DisplayMetrics {
            display_id: 1,
            bounds: LogicalRect::new(0.0, 0.0, 1512.0, 982.0),
            backing_scale_x: 2.0,
            backing_scale_y: 2.0,
            primary_display_height: 982.0,
        },
        overview_jpeg: vec![0xAB; overview],
        fovea_crop_jpeg: frame_id.is_multiple_of(3).then(|| vec![0xCD; 40 * 1024]),
        fovea_bounds: None,
        applied_opaque_masks: vec![],
    }
}

fn action(n: u64) -> (ToolKind, String, Option<String>) {
    match n % 4 {
        0 => (ToolKind::Drag, format!("slider(\"Exposure\", {n})"), None),
        1 => (
            ToolKind::TypeText,
            format!("type_text(\"secret-{n}\")"),
            None,
        ),
        2 => (
            ToolKind::Click,
            format!("approve(nonce=nonce-{n})"),
            Some(format!("my code is pin-{n}")),
        ),
        _ => (
            ToolKind::Click,
            "click(420, 300)".into(),
            Some("next clip".into()),
        ),
    }
}

fn percentile(samples: &mut [Duration], p: usize) -> Duration {
    samples.sort();
    samples[(samples.len() - 1) * p / 100]
}

fn assert_no_secrets(ctx: &str) {
    for leaked in ["secret-", "nonce-", "pin-", "Exposure", "420"] {
        assert!(
            !ctx.contains(leaked),
            "{leaked} leaked into rollover context:\n{ctx}"
        );
    }
    assert!(
        !ctx.contains('('),
        "call syntax survived compaction:\n{ctx}"
    );
}

#[test]
fn twelve_minute_session_with_rollovers_stays_bounded() {
    let mut mem = FourTierMemory::new(HOT_FRAMES, WARM_ENTRIES, VAULT_KEYFRAMES, VAULT_BYTES)
        .with_byte_limits(HOT_BYTES, WARM_BYTES, COLD_BYTES, GOAL_BYTES);
    let session = mem.begin_session();
    let stranger = FourTierMemory::default().begin_session();
    let (mut seed, mut generation, mut frame_id, mut actions) = (7u64, 1u64, 0u64, 0u64);
    mem.set_active_goal(session, generation, GOAL).unwrap();

    let mut provider = MockProvider::default();
    let (mut push_times, mut recall_times) = (Vec::new(), Vec::new());
    let (mut peak_bytes, mut last_keyframe, mut gen1_keyframe) = (0usize, None, None);

    let mut now_ms = 0;
    while now_ms <= SESSION_MS {
        if now_ms == PRIVACY_CHANGE_AT_MS {
            // A captured-but-undelivered frame from before the change must be refused.
            let late = frame(frame_id, now_ms, generation, &mut seed);
            generation += 1;
            mem.advance_policy_generation(generation);
            assert_eq!(
                mem.push_hot_frame(session, late, true),
                Err(ContextError::Stale)
            );
            assert!(mem.hot_frames(session, generation).unwrap().is_empty());
            let old = gen1_keyframe.expect("keyframes archived before the change");
            assert_eq!(
                mem.recall_frame(session, generation - 1, old),
                Err(ContextError::Stale)
            );
            assert_eq!(
                mem.recall_frame(session, generation, old),
                Err(ContextError::NotFound)
            );
            // The goal was checked under the old policy, so the host rechecks it before it
            // reaches a provider again.
            assert!(
                !mem.rollover_context(session, generation)
                    .unwrap()
                    .contains(GOAL)
            );
            mem.revalidate_goal(session, generation, |goal| goal == GOAL)
                .unwrap();
            last_keyframe = None;
        }

        frame_id += 1;
        let packet = frame(frame_id, now_ms, generation, &mut seed);
        let archive = frame_id % 10 == 0;
        let started = Instant::now();
        mem.push_hot_frame(session, packet, archive).unwrap();
        push_times.push(started.elapsed());
        if archive {
            last_keyframe = Some(frame_id);
            if generation == 1 {
                gen1_keyframe = Some(frame_id);
            }
        }

        if now_ms % 2_000 == 0 {
            actions += 1;
            let (tool, action_summary, user_utterance) = action(actions);
            mem.record_warm_event(
                session,
                generation,
                WarmLedgerEntry {
                    elapsed_ms: now_ms,
                    app_name: "Premiere Pro".into(),
                    tool,
                    action_summary,
                    outcome: ActionOutcome::Verified,
                    user_utterance,
                },
            )
            .unwrap();
        }

        if now_ms % 10_000 == 0
            && let Some(id) = last_keyframe
        {
            let started = Instant::now();
            let recalled = mem.recall_frame(session, generation, id);
            recall_times.push(started.elapsed());
            assert!(recalled.is_ok());
            assert_eq!(
                mem.recall_frame(stranger, generation, id),
                Err(ContextError::OutOfSession)
            );
        }

        let rollover = ROLLOVER_AT_MS.contains(&now_ms);
        if now_ms % 30_000 == 0 || rollover {
            // Compaction runs on its own thread while the session state stays untouched.
            let job = mem.begin_compaction(session).expect("active session");
            let compacted = std::thread::spawn(move || job.run()).join().unwrap();
            mem.finish_compaction(compacted)
                .expect("no competing compaction");
        }
        if rollover {
            provider.reconnect(mem.rollover_context(session, generation).unwrap());
        }

        peak_bytes = peak_bytes.max(mem.bytes_held());
        assert!(
            mem.bytes_held() <= BYTE_CAP,
            "byte cap exceeded at {now_ms} ms"
        );
        let hot_frames = mem.hot_frames(session, generation).unwrap();
        assert!(hot_frames.len() <= HOT_FRAMES);
        let hot: usize = hot_frames
            .iter()
            .map(|f| f.overview_jpeg.len() + f.fovea_crop_jpeg.as_ref().map_or(0, Vec::len))
            .sum();
        assert!(hot <= HOT_BYTES);
        assert!(
            mem.render_warm_context(session, generation)
                .unwrap()
                .lines()
                .count()
                <= WARM_ENTRIES
        );
        assert!(mem.cold_summary(session, generation).unwrap().len() <= COLD_BYTES);

        now_ms += TICK_MS;
    }

    assert_eq!(provider.seeded_contexts.len(), 2);
    for ctx in &provider.seeded_contexts {
        assert!(ctx.contains(GOAL));
        assert!(ctx.contains("type_text") && ctx.contains("drag"));
        assert_no_secrets(ctx);
    }

    let bytes_before_end = mem.bytes_held();
    mem.clear_session(session).unwrap();
    assert_eq!(mem.bytes_held(), 0);
    assert_eq!(
        mem.recall_frame(session, generation, frame_id),
        Err(ContextError::OutOfSession)
    );

    let pushes = push_times.len();
    let recalls = recall_times.len();
    println!(
        "simulated {} min, {pushes} frames, {actions} actions, {} rollovers, 1 privacy change\n\
         bytes held: peak {peak_bytes} / cap {BYTE_CAP}, at end {bytes_before_end}, after clear 0\n\
         push_hot_frame ({pushes}): p50 {:?}, p99 {:?}, max {:?}\n\
         recall_frame ({recalls}): p50 {:?}, p99 {:?}, max {:?}",
        SESSION_MS / 60_000,
        provider.seeded_contexts.len(),
        percentile(&mut push_times, 50),
        percentile(&mut push_times, 99),
        push_times[pushes - 1],
        percentile(&mut recall_times, 50),
        percentile(&mut recall_times, 99),
        recall_times[recalls - 1],
    );
}
