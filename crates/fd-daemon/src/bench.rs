//! Benchmark event format and runner. Format reference: `docs/BENCH_EVENTS.md`.

use fd_driver_mock::MockOsDriver;
use fd_executor::BurstExecutor;
use fd_protocol::actions::{AbortReason, ActionStep, MouseButton, SpeculativeActionBurst};
use fd_protocol::driver::OsDriver;
use fd_protocol::geometry::LogicalPoint;
use serde::{Deserialize, Serialize};
use std::collections::BTreeMap;
use std::fmt;
use std::sync::atomic::AtomicBool;
use std::time::Instant;

/// One JSON Lines record. Holds no audio, pixels, transcript or typed text, and
/// rejects unknown fields so a producer cannot add them.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct BenchEvent {
    pub run_id: String,
    pub seed: u64,
    pub task: String,
    /// 0 is the first action of the command.
    pub step: u32,
    /// 0 for the first try; each retry of the same step increments it.
    pub attempt: u32,
    pub frame_id: Option<u64>,
    /// Monotonic clock, comparable only within one run.
    pub t_ns: u64,
    pub event: EventKind,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "snake_case", deny_unknown_fields)]
pub enum EventKind {
    /// Starts the timer for step 0.
    SpeechEnd {},
    /// Fresh observation. The first one starts the timer for steps after 0.
    Observed {},
    FirstToken {},
    /// `action` is the `ActionStep` kind only, e.g. `click`. Never its arguments.
    ToolValidated {
        action: String,
    },
    ApprovalRequested {},
    ApprovalResolved {
        approved: bool,
    },
    Dispatched {},
    /// Stops the step timer.
    EffectObserved {},
    StepFailed {
        reason: AbortReason,
    },
    Handoff {},
    /// Provider session configured. `t_ns` counts from the connection attempt.
    SessionReady {},
    /// Provider detected the end of speech.
    Recognized {},
    /// Complete tool call that was not dispatched.
    ToolRejected {
        reason: crate::realtime::RejectReason,
    },
    /// Provider cancelled a response, for example on barge-in.
    ResponseCancelled {},
    /// Provider-reported token usage for one response, priced in integer micro-USD.
    Usage {
        input_text_tokens: u64,
        input_audio_tokens: u64,
        input_image_tokens: u64,
        cached_input_tokens: u64,
        output_text_tokens: u64,
        output_audio_tokens: u64,
        micro_usd: u64,
        audio_out_micro_usd: u64,
    },
    /// Cumulative session cost reported by OpenRouter; the last one is the session total.
    SessionCost {
        micro_usd: u64,
        duration_ms: u64,
    },
    /// Response audio received and dropped unplayed, in milliseconds of 24 kHz PCM16.
    AudioDiscarded {
        ms: u64,
    },
}

/// The `ActionStep` kind tag, so typed text and coordinates never reach the log.
pub fn action_name(step: &ActionStep) -> String {
    let value = serde_json::to_value(step).expect("ActionStep serializes");
    value["kind"]
        .as_str()
        .expect("ActionStep has a kind tag")
        .to_owned()
}

pub fn parse_jsonl(input: &str) -> Result<Vec<BenchEvent>, serde_json::Error> {
    input
        .lines()
        .filter(|line| !line.trim().is_empty())
        .map(serde_json::from_str)
        .collect()
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Stats {
    pub n: usize,
    pub median_ns: u64,
    /// Nearest-rank p95. Exploratory at small N.
    pub p95_ns: u64,
}

pub const MILESTONES: [&str; 4] = [
    "first_token",
    "tool_validated",
    "dispatched",
    "effect_observed",
];

#[derive(Debug, Default, PartialEq)]
pub struct Report {
    /// Indexed like `MILESTONES`. `None` when no succeeded step reached it.
    pub first_action: [Option<Stats>; 4],
    pub later_steps: [Option<Stats>; 4],
    pub steps: usize,
    pub first_try_successes: usize,
    pub retries: usize,
    pub prompts: usize,
    pub handoffs: usize,
    /// Approval waits, excluded from every latency above.
    pub human_wait_ns: u64,
}

fn milestone_index(kind: &EventKind) -> Option<usize> {
    match kind {
        EventKind::FirstToken {} => Some(0),
        EventKind::ToolValidated { .. } => Some(1),
        EventKind::Dispatched {} => Some(2),
        EventKind::EffectObserved {} => Some(3),
        _ => None,
    }
}

fn stats(mut samples: Vec<u64>) -> Option<Stats> {
    if samples.is_empty() {
        return None;
    }
    samples.sort_unstable();
    let n = samples.len();
    let median_ns = if n % 2 == 1 {
        samples[n / 2]
    } else {
        (samples[n / 2 - 1] + samples[n / 2]) / 2
    };
    let p95_ns = samples[(n * 95).div_ceil(100) - 1];
    Some(Stats {
        n,
        median_ns,
        p95_ns,
    })
}

/// Latency samples come from succeeded steps only: start to the last occurrence of
/// each milestone, minus approval waits that ended by then. Retries stay inside.
pub fn summarize(events: &[BenchEvent]) -> Report {
    let mut by_step: BTreeMap<(&str, u32), Vec<&BenchEvent>> = BTreeMap::new();
    for event in events {
        by_step
            .entry((&event.run_id, event.step))
            .or_default()
            .push(event);
    }
    let mut report = Report::default();
    let mut samples: [[Vec<u64>; 4]; 2] = Default::default();
    for ((_, step), mut step_events) in by_step {
        step_events.sort_by_key(|e| e.t_ns);
        report.steps += 1;
        let retries = step_events.iter().map(|e| e.attempt).max().unwrap_or(0);
        report.retries += retries as usize;

        let mut waits = Vec::new(); // (resolved_at, waited)
        let mut requested_at = None;
        let mut reached = [None; 4];
        let (mut effect, mut handed_off) = (false, false);
        for e in &step_events {
            match e.event {
                EventKind::ApprovalRequested {} => {
                    report.prompts += 1;
                    requested_at = Some(e.t_ns);
                }
                EventKind::ApprovalResolved { .. } => {
                    if let Some(at) = requested_at.take() {
                        waits.push((e.t_ns, e.t_ns - at));
                    }
                }
                EventKind::Handoff {} => handed_off = true,
                EventKind::EffectObserved {} => effect = true,
                _ => {}
            }
            if let Some(i) = milestone_index(&e.event) {
                reached[i] = Some(e.t_ns);
            }
        }
        report.handoffs += usize::from(handed_off);
        report.human_wait_ns += waits.iter().map(|w| w.1).sum::<u64>();
        let succeeded = effect && !handed_off;
        report.first_try_successes += usize::from(succeeded && retries == 0);

        let start_kind = if step == 0 {
            EventKind::SpeechEnd {}
        } else {
            EventKind::Observed {}
        };
        let start = step_events.iter().find(|e| e.event == start_kind);
        let (true, Some(start)) = (succeeded, start) else {
            continue;
        };
        for (phase, at) in samples[usize::from(step > 0)].iter_mut().zip(reached) {
            if let Some(at) = at {
                let waited: u64 = waits.iter().filter(|w| w.0 <= at).map(|w| w.1).sum();
                phase.push(at.saturating_sub(start.t_ns).saturating_sub(waited));
            }
        }
    }
    let [first, later] = samples;
    report.first_action = first.map(stats);
    report.later_steps = later.map(stats);
    report
}

impl fmt::Display for Report {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        let ms = |ns: u64| ns as f64 / 1e6;
        writeln!(
            f,
            "steps={} first_try_successes={} retries={} prompts={} handoffs={} human_wait={:.1}ms (excluded from latencies)",
            self.steps,
            self.first_try_successes,
            self.retries,
            self.prompts,
            self.handoffs,
            ms(self.human_wait_ns)
        )?;
        for (phase, all) in [
            ("first action", &self.first_action),
            ("later steps", &self.later_steps),
        ] {
            for (name, stats) in MILESTONES.iter().zip(all) {
                match stats {
                    Some(s) => writeln!(
                        f,
                        "{phase:<12} {name:<15} n={} median={:.1}ms p95~={:.1}ms",
                        s.n,
                        ms(s.median_ns),
                        ms(s.p95_ns)
                    )?,
                    None => writeln!(f, "{phase:<12} {name:<15} n=0")?,
                }
            }
        }
        Ok(())
    }
}

/// Click a seeded target per step through the real executor and the mock driver.
/// The model is not involved yet, so `first_token` is stamped right after observing.
pub fn run_mock(seeds: std::ops::Range<u64>, steps_per_run: u32) -> Vec<BenchEvent> {
    let mut events = Vec::new();
    for seed in seeds {
        let driver = MockOsDriver::default();
        *driver.next_hit_label.lock().unwrap() = Some("compose".into());
        let vad_barge_in = AtomicBool::new(false);
        let mut executor = BurstExecutor::new(&driver, &vad_barge_in);
        let observe = || {
            driver
                .capture_frame(None, &[])
                .expect("mock capture")
                .frame_id
        };
        let origin = Instant::now();
        let mut emit = |step, frame_id, event| {
            events.push(BenchEvent {
                run_id: format!("mock-{seed}"),
                seed,
                task: "mock_click".into(),
                step,
                attempt: 0,
                frame_id,
                t_ns: origin.elapsed().as_nanos() as u64,
                event,
            })
        };

        emit(0, None, EventKind::SpeechEnd {});
        for step in 0..steps_per_run {
            let frame = Some(observe());
            emit(step, frame, EventKind::Observed {});
            emit(step, frame, EventKind::FirstToken {});
            // shortcut: the mock hit-tests every point to one button, so the seed only moves the click; use a seeded fixture window once CHA-3 lands.
            let at = LogicalPoint::new(40.0 + (seed % 1400) as f64, 40.0 + f64::from(step % 900));
            let click = ActionStep::Click {
                at,
                button: MouseButton::Left,
                count: 1,
            };
            emit(
                step,
                frame,
                EventKind::ToolValidated {
                    action: action_name(&click),
                },
            );
            let burst = SpeculativeActionBurst {
                burst_id: format!("mock-{seed}-{step}"),
                steps: vec![click],
            };
            if let Some(reason) = executor.execute_burst(&burst, "benchmark click").aborted {
                emit(step, frame, EventKind::StepFailed { reason });
                break;
            }
            emit(step, frame, EventKind::Dispatched {});
            emit(step, Some(observe()), EventKind::EffectObserved {});
        }
    }
    events
}

#[cfg(test)]
mod tests {
    use super::*;

    const FIXTURE: &str = include_str!("../fixtures/failed_step_and_approval.jsonl");
    const MS: u64 = 1_000_000;

    fn effect(stats: &[Option<Stats>; 4]) -> Stats {
        stats[3].expect("effect_observed stats")
    }

    #[test]
    fn fixture_counts_retry_prompt_and_first_try_successes() {
        let report = summarize(&parse_jsonl(FIXTURE).unwrap());
        assert_eq!(report.steps, 4);
        assert_eq!(report.first_try_successes, 3);
        assert_eq!(report.retries, 1);
        assert_eq!(report.prompts, 1);
        assert_eq!(report.handoffs, 0);
    }

    #[test]
    fn fixture_keeps_human_wait_out_of_latency() {
        let report = summarize(&parse_jsonl(FIXTURE).unwrap());
        assert_eq!(report.human_wait_ns, 2_000 * MS);
        // fx-1 step 1 took 2230 ms wall clock, 2000 ms of it waiting on approval.
        let later = effect(&report.later_steps);
        assert_eq!(
            (later.n, later.median_ns, later.p95_ns),
            (2, 210 * MS, 230 * MS)
        );
        assert_eq!(report.later_steps[2].unwrap().p95_ns, 170 * MS);
    }

    #[test]
    fn fixture_first_action_includes_retry_time_from_speech_end() {
        let first = effect(&summarize(&parse_jsonl(FIXTURE).unwrap()).first_action);
        assert_eq!(
            (first.n, first.median_ns, first.p95_ns),
            (2, 340 * MS, 420 * MS)
        );
    }

    #[test]
    fn handoff_counts_and_is_not_a_latency_sample() {
        let mut events = parse_jsonl(FIXTURE).unwrap();
        events.retain(|e| !(e.run_id == "fx-2" && e.step == 1 && e.t_ns > 450 * MS));
        let mut handoff = events.last().unwrap().clone();
        (handoff.t_ns, handoff.event) = (900 * MS, EventKind::Handoff {});
        events.push(handoff);
        let report = summarize(&events);
        assert_eq!((report.handoffs, report.first_try_successes), (1, 2));
        assert_eq!(effect(&report.later_steps).n, 1);
    }

    #[test]
    fn rejects_fields_that_could_carry_audio_pixels_or_text() {
        let line = FIXTURE.lines().next().unwrap();
        for extra in [
            r#""transcript":"pay 500""#,
            r#""overview_jpeg":[255,216]"#,
            r#""audio":"AAAA""#,
        ] {
            let bad = line.replacen('{', &format!("{{{extra},"), 1);
            assert!(parse_jsonl(&bad).is_err(), "accepted {extra}");
        }
        let bad_kind = line.replace(
            r#"{"type":"speech_end"}"#,
            r#"{"type":"speech_end","text":"x"}"#,
        );
        assert!(parse_jsonl(&bad_kind).is_err());
    }

    #[test]
    fn action_name_drops_typed_text() {
        let step = ActionStep::TypeText {
            text: "hunter2".into(),
        };
        assert_eq!(action_name(&step), "type_text");
    }

    #[test]
    fn mock_run_records_every_milestone_and_no_frame_bytes() {
        let events = run_mock(0..3, 2);
        let report = summarize(&events);
        assert_eq!((report.steps, report.first_try_successes), (6, 6));
        assert!(
            report
                .first_action
                .iter()
                .chain(&report.later_steps)
                .all(|s| s.is_some_and(|s| s.n == 3))
        );
        assert!(
            events
                .iter()
                .all(|e| e.frame_id.is_some() || e.event == EventKind::SpeechEnd {})
        );
        let log: String = events
            .iter()
            .map(|e| serde_json::to_string(e).unwrap())
            .collect();
        assert!(
            !log.contains("255,216"),
            "mock JPEG bytes leaked into the log"
        );
    }

    #[test]
    fn display_labels_p95_as_exploratory() {
        let text = summarize(&parse_jsonl(FIXTURE).unwrap()).to_string();
        assert!(text.contains("human_wait=2000.0ms"), "{text}");
        assert!(text.contains("p95~"), "{text}");
    }
}
