//! Scenario tests on synthetic fixtures generated in code. No recorded audio exists yet
//! (CHA-12 has not fixed the Swift–Rust contract), so these signals only approximate real
//! rooms, voices, keyboards and videos: they pin the intended behaviour, not field accuracy.

use fd_audio::{
    FRAME_MS, FRAME_SAMPLES, SAMPLE_RATE_HZ, SpeechEvent, SpeechTimeline, TimelineError,
};
use fd_driver_mock::MockOsDriver;
use fd_executor::BurstExecutor;
use fd_protocol::actions::{
    AbortReason, ActionStep, KeyModifier, ShortcutKey, SpeculativeActionBurst,
};
use fd_protocol::geometry::LogicalPoint;
use fd_protocol::overlay::HostUiCommand;
use std::f32::consts::TAU;
use std::sync::atomic::{AtomicBool, Ordering};

struct Rng(u32);

impl Rng {
    /// Uniform in `[-1, 1)`.
    fn next(&mut self) -> f32 {
        self.0 ^= self.0 << 13;
        self.0 ^= self.0 >> 17;
        self.0 ^= self.0 << 5;
        self.0 as f32 / u32::MAX as f32 * 2.0 - 1.0
    }
}

fn render(ms: u64, mut sample: impl FnMut(f32) -> f32) -> Vec<f32> {
    let n = (ms as f32 / 1000.0 * SAMPLE_RATE_HZ) as usize;
    (0..n).map(|i| sample(i as f32 / SAMPLE_RATE_HZ)).collect()
}

/// Room tone: white noise near -75 dBFS.
fn room(rng: &mut Rng) -> f32 {
    0.0003 * rng.next()
}

/// Voiced vowel: harmonics of `f0` shaped by three formant bumps.
fn vowel(t: f32, f0: f32) -> f32 {
    let formant = |f: f32| {
        [(500.0, 1.0), (1500.0, 0.6), (2500.0, 0.3)]
            .iter()
            .map(|(c, g)| g * (-((f - c) / 200.0).powi(2)).exp())
            .sum::<f32>()
    };
    (1..=25)
        .map(|h| {
            let f = f0 * h as f32;
            formant(f) * (TAU * f * t).sin()
        })
        .sum::<f32>()
}

/// Syllables 220 ms long with 100 ms pauses, rotating pitch like intonation.
fn speech(t: f32, amplitude: f32, phase_s: f32) -> f32 {
    let pos = (t + phase_s) % 0.32;
    if pos > 0.22 {
        return 0.0;
    }
    let f0 = [130.0, 150.0, 170.0][((t + phase_s) / 0.32) as usize % 3];
    let ramp = (pos / 0.01).min(1.0) * ((0.22 - pos) / 0.01).min(1.0);
    amplitude * ramp * vowel(t, f0)
}

/// Mechanical key clicks: 6 ms decaying noise bursts every ~140 ms.
fn typing(t: f32, rng: &mut Rng) -> f32 {
    let pos = t % 0.14;
    if pos < 0.006 {
        0.5 * (-pos / 0.0015).exp() * rng.next()
    } else {
        0.0
    }
}

/// Room chatter: four overlapping distant talkers, so the babble rarely pauses.
fn babble(t: f32) -> f32 {
    [(1.0, 0.0), (1.07, 0.08), (0.93, 0.16), (1.13, 0.24)]
        .iter()
        .map(|(rate, phase)| speech(t * rate, 0.004, *phase))
        .sum()
}

/// Steady video soundtrack: a sustained chord at constant level.
fn video(t: f32) -> f32 {
    [196.0, 247.0, 294.0, 392.0, 587.0, 880.0]
        .iter()
        .map(|f| 0.012 * (TAU * f * t).sin())
        .sum()
}

fn feed(tl: &mut SpeechTimeline, start_ms: u64, pcm: &[f32]) -> Vec<SpeechEvent> {
    pcm.as_chunks::<FRAME_SAMPLES>()
        .0
        .iter()
        .enumerate()
        .filter_map(|(i, frame)| tl.push_pcm_frame(start_ms + i as u64 * FRAME_MS, frame))
        .collect()
}

/// 1 s room tone, `speech_ms` of speech, then 1 s room tone, starting at `start_ms`.
fn utterance(tl: &mut SpeechTimeline, start_ms: u64, speech_ms: u64) -> Vec<SpeechEvent> {
    let mut rng = Rng(7);
    let mut events = feed(tl, start_ms, &render(1000, |_| room(&mut rng)));
    events.extend(feed(
        tl,
        start_ms + 1000,
        &render(speech_ms, |t| speech(t, 0.05, 0.0) + room(&mut rng)),
    ));
    events.extend(feed(
        tl,
        start_ms + 1000 + speech_ms,
        &render(1000, |_| room(&mut rng)),
    ));
    events
}

#[test]
fn speech_onset_is_stamped_at_the_first_gated_frame_and_fires_cancel() {
    let cancel = AtomicBool::new(false);
    let mut tl = SpeechTimeline::new(&cancel);
    let events = utterance(&mut tl, 0, 900);
    let SpeechEvent::Onset { time_ms: onset } = events[0] else {
        panic!("{events:?}")
    };
    assert!((1000..=1020).contains(&onset), "onset {onset}");
    assert!(
        matches!(events[1], SpeechEvent::Ended { time_ms } if (1800..=1900).contains(&time_ms))
    );
    assert_eq!(
        events.len(),
        2,
        "pauses between syllables stay within one utterance"
    );
    assert!(cancel.load(Ordering::Acquire));
}

#[test]
fn keyboard_clicks_never_open_the_gate() {
    let cancel = AtomicBool::new(false);
    let mut tl = SpeechTimeline::new(&cancel);
    let mut rng = Rng(11);
    let pcm = render(3000, |t| typing(t, &mut rng) + room(&mut rng));
    assert_eq!(feed(&mut tl, 0, &pcm), vec![]);
    assert!(!cancel.load(Ordering::Acquire));
}

#[test]
fn steady_video_playback_raises_the_threshold_but_louder_speech_still_cuts_through() {
    let cancel = AtomicBool::new(false);
    let mut tl = SpeechTimeline::new(&cancel);
    let mut rng = Rng(13);
    assert_eq!(
        feed(&mut tl, 0, &render(3000, |t| video(t) + room(&mut rng))),
        vec![]
    );
    assert!(!cancel.load(Ordering::Acquire));

    let over_video = render(600, |t| speech(t, 0.2, 0.0) + video(t) + room(&mut rng));
    let events = feed(&mut tl, 3000, &over_video);
    assert!(
        matches!(events.first(), Some(SpeechEvent::Onset { .. })),
        "{events:?}"
    );
}

#[test]
fn room_chatter_stays_below_the_adaptive_threshold() {
    let cancel = AtomicBool::new(false);
    let mut tl = SpeechTimeline::new(&cancel);
    let mut rng = Rng(17);
    // Includes a 60 ms gap near 2.5 s where all four talkers pause at once.
    let chatter = render(4000, |t| babble(t) + room(&mut rng));
    assert_eq!(feed(&mut tl, 0, &chatter), vec![]);
    assert!(!cancel.load(Ordering::Acquire));
}

#[test]
fn interruption_clears_only_after_the_utterance_ends() {
    let cancel = AtomicBool::new(false);
    let mut tl = SpeechTimeline::new(&cancel);
    let mut rng = Rng(19);
    feed(&mut tl, 0, &render(500, |_| room(&mut rng)));
    feed(
        &mut tl,
        500,
        &render(400, |t| speech(t, 0.05, 0.0) + room(&mut rng)),
    );
    assert!(cancel.load(Ordering::Acquire));
    assert_eq!(
        tl.clear_interruption(),
        Err(TimelineError::UtteranceInProgress)
    );
    assert!(cancel.load(Ordering::Acquire));

    feed(&mut tl, 900, &render(500, |_| room(&mut rng)));
    assert_eq!(tl.clear_interruption(), Ok(()));
    assert!(!cancel.load(Ordering::Acquire));
}

fn one_step(step: ActionStep) -> SpeculativeActionBurst {
    SpeculativeActionBurst {
        burst_id: "b".into(),
        steps: vec![step],
    }
}

#[test]
fn speech_cancels_the_running_action_through_the_executor_hook() {
    let driver = MockOsDriver::default();
    let cancel = AtomicBool::new(false);
    let mut exec = BurstExecutor::new(&driver, &cancel);
    let mut tl = SpeechTimeline::new(&cancel);
    let arrow = one_step(ActionStep::Shortcut {
        modifiers: vec![],
        key: ShortcutKey::ArrowLeft,
    });

    utterance(&mut tl, 0, 600);
    let report = exec.execute_burst(&arrow, "");
    assert_eq!(report.aborted, Some(AbortReason::VadBargeIn));
    assert!(driver.injected_steps.lock().unwrap().is_empty());

    tl.clear_interruption().unwrap();
    assert_eq!(exec.execute_burst(&arrow, "").completed_steps, 1);
}

#[test]
fn spoken_yes_cancels_a_pending_approval_and_never_grants_it() {
    let driver = MockOsDriver::default();
    let cancel = AtomicBool::new(false);
    let mut exec = BurstExecutor::new(&driver, &cancel);
    let mut tl = SpeechTimeline::new(&cancel);
    let send = one_step(ActionStep::Shortcut {
        modifiers: vec![KeyModifier::Cmd],
        key: ShortcutKey::Enter,
    });
    let report = exec.execute_burst(&send, "send the email");
    assert_eq!(report.aborted, Some(AbortReason::ConfirmationRequired));
    let Some(HostUiCommand::PresentNativeConfirmation { approval_token, .. }) =
        driver.host_ui_commands.lock().unwrap().last().cloned()
    else {
        panic!("missing native prompt")
    };

    for event in utterance(&mut tl, 0, 300) {
        // Exhaustive on purpose: adding an approval-shaped variant must break this test.
        match event {
            SpeechEvent::Onset { .. }
            | SpeechEvent::Ended { .. }
            | SpeechEvent::AudioOutOfOrder { .. } => {}
        }
    }
    // Even a host approval racing the spoken "yes" is refused while voice holds the cancel.
    assert_eq!(
        exec.resolve_confirmation(&approval_token, true),
        Err(AbortReason::VadBargeIn)
    );
    assert!(driver.injected_steps.lock().unwrap().is_empty());
}

#[test]
fn command_from_before_a_barge_in_is_stale() {
    let cancel = AtomicBool::new(false);
    let mut tl = SpeechTimeline::new(&cancel);
    let events = utterance(&mut tl, 0, 600);
    let SpeechEvent::Ended { time_ms: first_end } = events[1] else {
        panic!("{events:?}")
    };
    assert_eq!(tl.ensure_fresh(first_end), Ok(()));

    let events = utterance(&mut tl, 3000, 600);
    let SpeechEvent::Ended {
        time_ms: second_end,
    } = events[1]
    else {
        panic!("{events:?}")
    };
    assert_eq!(tl.ensure_fresh(first_end), Err(TimelineError::StaleCommand));
    assert_eq!(tl.ensure_fresh(second_end), Ok(()));
}

const A: LogicalPoint = LogicalPoint { x: 300.0, y: 400.0 };

#[test]
fn parked_cursor_binds_when_the_host_samples_it_periodically() {
    let cancel = AtomicBool::new(false);
    let mut tl = SpeechTimeline::new(&cancel);
    // The OS sends no move events for a parked cursor, so the host polls it every 20 ms.
    for t in (0..3000).step_by(20) {
        tl.push_cursor(t, A);
    }
    let events = utterance(&mut tl, 0, 900);
    let (SpeechEvent::Onset { time_ms: start }, SpeechEvent::Ended { time_ms: end }) =
        (events[0], events[1])
    else {
        panic!("{events:?}")
    };
    assert_eq!(tl.bind_deictic(start, start + 400, end), Ok(A));
}

#[test]
fn moving_cursor_is_never_interpolated_into_a_target() {
    let cancel = AtomicBool::new(false);
    let mut tl = SpeechTimeline::new(&cancel);
    for (i, t) in (0..3000).step_by(20).enumerate() {
        tl.push_cursor(t, LogicalPoint::new(100.0 + 15.0 * i as f64, 400.0));
    }
    assert_eq!(
        tl.bind_deictic(1000, 1400, 1900),
        Err(TimelineError::NoUnambiguousDwell)
    );
}

#[test]
fn jittery_dwell_binds_to_a_recorded_sample_not_an_invented_mean() {
    let cancel = AtomicBool::new(false);
    let mut tl = SpeechTimeline::new(&cancel);
    // Recorded through 1520 ms, past the word window's end at 1510 ms.
    let recorded: Vec<LogicalPoint> = (0..12)
        .map(|i| LogicalPoint::new(300.0 + [0.0, 1.5, -1.0, 2.0][i % 4], 400.0 - (i % 3) as f64))
        .collect();
    for (i, p) in recorded.iter().enumerate() {
        tl.push_cursor(1300 + 20 * i as u64, *p);
    }
    let bound = tl.bind_deictic(1300, 1400, 1480).unwrap();
    assert!(recorded.contains(&bound), "{bound:?}");
}

#[test]
fn ambiguous_dwell_between_two_targets_binds_neither() {
    let cancel = AtomicBool::new(false);
    let mut tl = SpeechTimeline::new(&cancel);
    for t in (760..=960).step_by(20) {
        tl.push_cursor(t, A);
    }
    // Polled from the word window's start (750 ms) until past the word window's end at 1110 ms, so the history is complete.
    for t in (980..=1120).step_by(20) {
        tl.push_cursor(t, LogicalPoint::new(340.0, 400.0));
    }
    assert_eq!(
        tl.bind_deictic(850, 1000, 1100),
        Err(TimelineError::NoUnambiguousDwell)
    );
}

#[test]
fn deictic_command_from_before_a_barge_in_is_rejected_even_with_a_dwell() {
    let cancel = AtomicBool::new(false);
    let mut tl = SpeechTimeline::new(&cancel);
    for t in (0..6000).step_by(20) {
        tl.push_cursor(t, A);
    }
    utterance(&mut tl, 0, 600);
    utterance(&mut tl, 3000, 600);
    assert_eq!(
        tl.bind_deictic(1000, 1200, 1600),
        Err(TimelineError::StaleCommand)
    );
}

#[test]
fn a_long_command_with_natural_pauses_is_one_utterance() {
    let cancel = AtomicBool::new(false);
    let mut tl = SpeechTimeline::new(&cancel);
    let events = utterance(&mut tl, 0, 6000);
    assert!(
        matches!(
            events[..],
            [
                SpeechEvent::Onset { .. },
                SpeechEvent::Ended {
                    time_ms: 6800..=7000
                }
            ]
        ),
        "{events:?}"
    );
}

const B: LogicalPoint = LogicalPoint { x: 500.0, y: 400.0 };

/// Cursor on A until `move_ms`, then on B, polled every 20 ms up to `until_ms`.
fn a_then_b(tl: &mut SpeechTimeline, move_ms: u64, until_ms: u64) {
    for t in (0..=until_ms).step_by(20) {
        tl.push_cursor(t, if t < move_ms { A } else { B });
    }
}

#[test]
fn delayed_bind_abstains_once_the_words_cursor_history_is_evicted() {
    let cancel = AtomicBool::new(false);
    let mut tl = SpeechTimeline::new(&cancel);
    // "here" at 1.1 s on A, cursor moves to B at 1.5 s, utterance ends at 4 s.
    a_then_b(&mut tl, 1500, 4100);
    assert_eq!(tl.bind_deictic(1000, 1100, 4000), Ok(A));
    for t in (4120..=7000).step_by(20) {
        tl.push_cursor(t, B);
    }
    assert_eq!(
        tl.bind_deictic(1000, 1100, 4000),
        Err(TimelineError::NoUnambiguousDwell)
    );
}

#[test]
fn long_utterance_outliving_cursor_retention_abstains() {
    let cancel = AtomicBool::new(false);
    let mut tl = SpeechTimeline::new(&cancel);
    a_then_b(&mut tl, 1500, 6500);
    // The start already aged out, so this is final even before the end is recorded.
    assert_eq!(
        tl.bind_deictic(1000, 1100, 7000),
        Err(TimelineError::NoUnambiguousDwell)
    );
    a_then_b(&mut tl, 1500, 7100);
    assert_eq!(
        tl.bind_deictic(1000, 1100, 7000),
        Err(TimelineError::NoUnambiguousDwell)
    );
}

#[test]
fn arriving_at_b_around_word_onset_binds_b_or_abstains() {
    for arrival_offset in [-20_i64, 0, 20] {
        let cancel = AtomicBool::new(false);
        let mut tl = SpeechTimeline::new(&cancel);
        let word = 2000;
        a_then_b(&mut tl, (word + arrival_offset) as u64, 2600);
        let bound = tl.bind_deictic(1900, word as u64, 2500);
        assert!(
            matches!(bound, Ok(B) | Err(TimelineError::NoUnambiguousDwell)),
            "arrival {arrival_offset} ms: {bound:?}"
        );
    }
}

#[test]
fn slow_continuous_glide_never_binds_a_mid_glide_point() {
    for pt_per_s in [50.0, 100.0, 200.0] {
        let cancel = AtomicBool::new(false);
        let mut tl = SpeechTimeline::new(&cancel);
        for t in (0..3000).step_by(20) {
            tl.push_cursor(
                t,
                LogicalPoint::new(100.0 + pt_per_s * t as f64 / 1000.0, 400.0),
            );
        }
        assert_eq!(
            tl.bind_deictic(1000, 1400, 1900),
            Err(TimelineError::NoUnambiguousDwell),
            "{pt_per_s} pt/s"
        );
    }
}

/// Steady tonal source, e.g. a fan whine or a held synth note.
fn tone(t: f32, amplitude: f32) -> f32 {
    amplitude * (TAU * 440.0 * t).sin()
}

#[test]
fn sustained_tone_releases_the_gate_within_1_7_s_at_any_level() {
    for amplitude in [0.02, 0.3] {
        let cancel = AtomicBool::new(false);
        let mut tl = SpeechTimeline::new(&cancel);
        let mut rng = Rng(23);
        let mut events = feed(&mut tl, 0, &render(3000, |_| room(&mut rng)));
        events.extend(feed(
            &mut tl,
            3000,
            &render(9000, |t| tone(t, amplitude) + room(&mut rng)),
        ));
        assert!(
            matches!(
                events[..],
                [
                    SpeechEvent::Onset {
                        time_ms: 3000..=3020
                    },
                    SpeechEvent::Ended { time_ms: ..=4700 }
                ]
            ),
            "amplitude {amplitude}: {events:?}"
        );
    }
}

#[test]
fn louder_command_during_a_sustained_tone_gets_its_own_onset() {
    let cancel = AtomicBool::new(false);
    let mut tl = SpeechTimeline::new(&cancel);
    let mut rng = Rng(29);
    let mut events = feed(&mut tl, 0, &render(3000, |_| room(&mut rng)));
    events.extend(feed(
        &mut tl,
        3000,
        &render(2000, |t| tone(t, 0.02) + room(&mut rng)),
    ));
    events.extend(feed(
        &mut tl,
        5000,
        &render(1000, |t| {
            speech(t, 0.2, 0.0) + tone(t, 0.02) + room(&mut rng)
        }),
    ));
    let onsets: Vec<u64> = events
        .iter()
        .filter_map(|e| match e {
            SpeechEvent::Onset { time_ms } => Some(*time_ms),
            _ => None,
        })
        .collect();
    assert!(matches!(onsets[..], [_, 5000..=5100]), "{events:?}");
}

#[test]
fn a_capture_gap_never_joins_voiced_frames_across_it() {
    let voiced = |ms| render(ms, |t| 0.05 * vowel(t, 150.0));
    // Three voiced frames, dropped audio, one voiced frame: never four contiguous frames.
    let cancel = AtomicBool::new(false);
    let mut tl = SpeechTimeline::new(&cancel);
    let mut rng = Rng(31);
    let mut events = feed(&mut tl, 0, &render(1000, |_| room(&mut rng)));
    events.extend(feed(&mut tl, 1000, &voiced(60)));
    events.extend(feed(&mut tl, 9000, &voiced(20)));
    assert_eq!(events, vec![]);
    assert!(!cancel.load(Ordering::Acquire));

    // Speech, dropped audio, speech: two utterances, the first ending at the gap.
    let mut tl = SpeechTimeline::new(&cancel);
    let mut events = feed(&mut tl, 0, &render(1000, |_| room(&mut rng)));
    events.extend(feed(&mut tl, 1000, &voiced(600)));
    events.extend(feed(&mut tl, 4000, &voiced(600)));
    events.extend(feed(&mut tl, 4600, &render(1000, |_| room(&mut rng))));
    assert!(
        matches!(
            events[..],
            [
                SpeechEvent::Onset { .. },
                SpeechEvent::Ended { time_ms: ..=1600 },
                SpeechEvent::Onset { time_ms: 4000.. },
                SpeechEvent::Ended { .. }
            ]
        ),
        "{events:?}"
    );
}

#[test]
fn speech_onset_invalidates_an_armed_approval_before_the_gate_clears() {
    let driver = MockOsDriver::default();
    let cancel = AtomicBool::new(false);
    let mut exec = BurstExecutor::new(&driver, &cancel);
    let mut tl = SpeechTimeline::new(&cancel);
    let send = one_step(ActionStep::Shortcut {
        modifiers: vec![KeyModifier::Cmd],
        key: ShortcutKey::Enter,
    });
    exec.execute_burst(&send, "send the email");
    let Some(HostUiCommand::PresentNativeConfirmation { approval_token, .. }) =
        driver.host_ui_commands.lock().unwrap().last().cloned()
    else {
        panic!("missing native prompt")
    };

    // Host contract: every onset cancels the outstanding approval.
    for event in utterance(&mut tl, 0, 300) {
        if let SpeechEvent::Onset { .. } = event {
            exec.cancel_confirmation().unwrap();
        }
    }
    tl.clear_interruption().unwrap();
    assert!(exec.resolve_confirmation(&approval_token, true).is_err());
    assert!(driver.injected_steps.lock().unwrap().is_empty());
    assert!(matches!(
        driver.host_ui_commands.lock().unwrap().last(),
        Some(HostUiCommand::DismissNativeConfirmation { .. })
    ));
}

#[test]
fn delayed_bind_never_turns_a_hop_at_word_onset_into_a_target() {
    let cancel = AtomicBool::new(false);
    let mut tl = SpeechTimeline::new(&cancel);
    // "here" at 2 s; cursor on A through +30 ms, then on B: dwells on both are a coin toss.
    a_then_b(&mut tl, 2030, 2500);
    assert_eq!(
        tl.bind_deictic(1900, 2000, 2500),
        Err(TimelineError::NoUnambiguousDwell)
    );
    // Binding later, after eviction has shortened A's dwell, must not pick B.
    for t in (2510..=8000).step_by(10) {
        tl.push_cursor(t, B);
        assert_eq!(
            tl.bind_deictic(1900, 2000, 2500),
            Err(TimelineError::NoUnambiguousDwell),
            "newest sample {t} ms"
        );
    }
}

#[test]
fn waiting_never_turns_an_abstention_into_a_target_for_any_hop_time() {
    for move_offset in (-60_i64..=60).step_by(10) {
        let cancel = AtomicBool::new(false);
        let mut tl = SpeechTimeline::new(&cancel);
        a_then_b(&mut tl, (2000 + move_offset) as u64, 2500);
        let first = tl.bind_deictic(1900, 2000, 2500);
        let mut abstained = first.is_err();
        for t in (2510..=8000).step_by(10) {
            tl.push_cursor(t, B);
            let now = tl.bind_deictic(1900, 2000, 2500);
            if abstained || now.is_err() {
                abstained = true;
                assert_eq!(
                    now,
                    Err(TimelineError::NoUnambiguousDwell),
                    "hop {move_offset} ms, newest sample {t} ms"
                );
            } else {
                assert_eq!(now, first, "hop {move_offset} ms, newest sample {t} ms");
            }
        }
        assert!(abstained, "hop {move_offset} ms never aged out");
    }
}

#[test]
fn bind_is_pending_until_cursor_history_reaches_the_window_end() {
    let cancel = AtomicBool::new(false);
    let mut tl = SpeechTimeline::new(&cancel);
    // At 2080 ms B's dwell is still forming; it competes with A once recorded through 2100 ms.
    a_then_b(&mut tl, 2030, 2080);
    assert_eq!(
        tl.bind_deictic(1900, 2000, 2050),
        Err(TimelineError::CursorHistoryPending)
    );
    for t in (2100..=8000).step_by(20) {
        tl.push_cursor(t, B);
        let expected = if t < 2110 {
            TimelineError::CursorHistoryPending
        } else {
            TimelineError::NoUnambiguousDwell
        };
        assert_eq!(
            tl.bind_deictic(1900, 2000, 2050),
            Err(expected),
            "newest sample {t} ms"
        );
    }
}

#[test]
fn a_word_ending_the_utterance_waits_for_its_window_then_binds_until_evicted() {
    let cancel = AtomicBool::new(false);
    let mut tl = SpeechTimeline::new(&cancel);
    for t in (0..=2500).step_by(20) {
        tl.push_cursor(t, A);
    }
    // "here" 50 ms before the end: its window runs to 2560 ms, its utterance from 1900 ms.
    for t in (2510..=8000).step_by(10) {
        tl.push_cursor(t, A);
        let expected = match t {
            ..2560 => Err(TimelineError::CursorHistoryPending),
            2560..=6900 => Ok(A),
            _ => Err(TimelineError::NoUnambiguousDwell),
        };
        assert_eq!(
            tl.bind_deictic(1900, 2450, 2500),
            expected,
            "newest sample {t} ms"
        );
    }
}

#[test]
fn prads_out_of_order_sequence_neither_panics_nor_creates_a_dwell() {
    let cancel = AtomicBool::new(false);
    let mut tl = SpeechTimeline::new(&cancel);
    for t in [1100, 1000, 1020] {
        tl.push_cursor(t, A);
    }
    tl.push_cursor(1200, B);
    assert_eq!(
        tl.bind_deictic(950, 1000, 1150),
        Err(TimelineError::NoUnambiguousDwell)
    );
}

#[test]
fn late_cursor_samples_are_dropped_not_inserted() {
    let cancel = AtomicBool::new(false);
    let mut tl = SpeechTimeline::new(&cancel);
    // A cursor moving 15 pt per 20 ms poll through the word window: no dwell.
    for (i, t) in (700..=1200).step_by(20).enumerate() {
        tl.push_cursor(t, LogicalPoint::new(100.0 + 15.0 * i as f64, 400.0));
    }
    // Delivered late, these would form a dwell on A at the word if kept.
    for t in (1010..=1090).step_by(20) {
        tl.push_cursor(t, A);
    }
    tl.push_cursor(1200, A);
    assert_eq!(
        tl.bind_deictic(950, 1000, 1150),
        Err(TimelineError::NoUnambiguousDwell)
    );
}

#[test]
fn duplicated_pcm_frames_cannot_open_the_gate() {
    let voiced = render(40, |t| 0.05 * vowel(t, 150.0));
    let cancel = AtomicBool::new(false);
    let mut tl = SpeechTimeline::new(&cancel);
    let mut rng = Rng(37);
    let mut events = feed(&mut tl, 0, &render(1000, |_| room(&mut rng)));
    // Two voiced frames, each delivered twice: 40 ms of audio is not the gate's 80 ms.
    for (i, frame) in voiced.as_chunks::<FRAME_SAMPLES>().0.iter().enumerate() {
        let start = 1000 + i as u64 * FRAME_MS;
        events.extend(tl.push_pcm_frame(start, frame));
        events.extend(tl.push_pcm_frame(start, frame));
    }
    assert_eq!(events, vec![]);
    assert!(!cancel.load(Ordering::Acquire));
}

fn only_out_of_order(events: &[SpeechEvent], frames: usize) -> bool {
    events.len() == frames
        && events
            .iter()
            .all(|e| matches!(e, SpeechEvent::AudioOutOfOrder { .. }))
}

#[test]
fn replayed_pcm_reports_only_unheard_audio_and_holds_the_cancel_flag() {
    let cancel = AtomicBool::new(false);
    let mut tl = SpeechTimeline::new(&cancel);
    utterance(&mut tl, 0, 600);
    tl.clear_interruption().unwrap();
    // A buffer replayed with timestamps inside the finished utterance.
    let replay = render(600, |t| speech(t, 0.05, 0.0));
    assert!(only_out_of_order(&feed(&mut tl, 1000, &replay), 30));
    assert!(cancel.load(Ordering::Acquire));
    assert_eq!(tl.clear_interruption(), Err(TimelineError::AudioOutOfOrder));
    feed(&mut tl, 2600, &render(20, |_| 0.0));
    assert_eq!(tl.clear_interruption(), Ok(()));
}

#[test]
fn one_frame_stamped_ahead_cannot_silence_barge_in() {
    let cancel = AtomicBool::new(false);
    let mut tl = SpeechTimeline::new(&cancel);
    let mut rng = Rng(41);
    feed(&mut tl, 0, &render(1000, |_| room(&mut rng)));
    feed(&mut tl, 5000, &render(20, |_| room(&mut rng)));
    // Speech on the real clock is now behind accepted audio and can't be heard: hold the cancel.
    let command = render(900, |t| speech(t, 0.05, 0.0) + room(&mut rng));
    assert!(only_out_of_order(&feed(&mut tl, 1000, &command), 45));
    assert!(cancel.load(Ordering::Acquire));
    assert_eq!(tl.clear_interruption(), Err(TimelineError::AudioOutOfOrder));
    feed(&mut tl, 5020, &render(20, |_| room(&mut rng)));
    assert_eq!(tl.clear_interruption(), Ok(()));
}

#[test]
fn unheard_correction_invalidates_an_armed_approval_before_the_gate_clears() {
    let driver = MockOsDriver::default();
    let cancel = AtomicBool::new(false);
    let mut exec = BurstExecutor::new(&driver, &cancel);
    let mut tl = SpeechTimeline::new(&cancel);
    let mut rng = Rng(43);
    feed(&mut tl, 0, &render(1000, |_| room(&mut rng)));
    let send = one_step(ActionStep::Shortcut {
        modifiers: vec![KeyModifier::Cmd],
        key: ShortcutKey::Enter,
    });
    exec.execute_burst(&send, "send the email");
    let Some(HostUiCommand::PresentNativeConfirmation { approval_token, .. }) =
        driver.host_ui_commands.lock().unwrap().last().cloned()
    else {
        panic!("missing native prompt")
    };

    // A spoken correction stamped in the past is dropped unheard: no Onset, only AudioOutOfOrder.
    let correction = render(600, |t| speech(t, 0.05, 0.0) + room(&mut rng));
    for event in feed(&mut tl, 300, &correction) {
        // Host contract: cancel on every Onset and every AudioOutOfOrder.
        if let SpeechEvent::Onset { .. } | SpeechEvent::AudioOutOfOrder { .. } = event {
            exec.cancel_confirmation().unwrap();
        }
    }
    feed(&mut tl, 1000, &render(20, |_| room(&mut rng)));
    tl.clear_interruption().unwrap();
    assert!(exec.resolve_confirmation(&approval_token, true).is_err());
    assert!(driver.injected_steps.lock().unwrap().is_empty());
    assert!(matches!(
        driver.host_ui_commands.lock().unwrap().last(),
        Some(HostUiCommand::DismissNativeConfirmation { .. })
    ));
}

#[test]
fn timestamps_near_u64_max_never_panic() {
    let cancel = AtomicBool::new(false);
    let mut tl = SpeechTimeline::new(&cancel);
    let max = u64::MAX;
    for t in (max - 600..=max).step_by(20) {
        tl.push_cursor(t, if t < max - 100 { A } else { B });
    }
    assert_eq!(tl.bind_deictic(max - 300, max - 250, max - 50), Ok(A));
    assert_eq!(tl.bind_deictic(max, max, max), Ok(B));
    let silence = [0.0; FRAME_SAMPLES];
    assert_eq!(tl.push_pcm_frame(max - 5, &silence), None);
    assert_eq!(tl.push_pcm_frame(max, &silence), None);
}

#[test]
fn unrecorded_word_window_evidence_abstains() {
    let bind = |tl: &SpeechTimeline| tl.bind_deictic(1950, 2000, 2100);
    // Full history: A until 1980 ms, B from 2000 ms, a coin toss.
    let cancel = AtomicBool::new(false);
    let mut tl = SpeechTimeline::new(&cancel);
    a_then_b(&mut tl, 1990, 2300);
    assert_eq!(bind(&tl), Err(TimelineError::NoUnambiguousDwell));

    // A fresh timeline that never saw A.
    let mut tl = SpeechTimeline::new(&cancel);
    for t in (2000..=2300).step_by(20) {
        tl.push_cursor(t, B);
    }
    assert_eq!(bind(&tl), Err(TimelineError::NoUnambiguousDwell));

    // The poller stalled from 1860 to 1960 ms while the cursor sat on A.
    let mut tl = SpeechTimeline::new(&cancel);
    for t in (0..=2300)
        .step_by(20)
        .filter(|t| !(1860..=1960).contains(t))
    {
        tl.push_cursor(t, if t < 1990 { A } else { B });
    }
    assert_eq!(bind(&tl), Err(TimelineError::NoUnambiguousDwell));
}
