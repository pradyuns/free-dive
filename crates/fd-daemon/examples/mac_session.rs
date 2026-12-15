//! Mac fixture replay. Apply the stricter whole-command contract before CHA-4
//! computes milestone distributions, without changing other providers' reports.
//! CHA-10: `--split <name> --usage <adapter trace>` scores several reserved suites of one
//! split, mode and provider, with cost from the adapter's usage events.
#[path = "m0/stops.rs"]
mod stops;
use fd_daemon::bench::{self, ActionKind::*, BenchEvent, EventKind::*, FailureCode};
use fd_daemon::prefill;
use std::collections::{BTreeMap, BTreeSet};
use std::{io::Read, process::ExitCode};
use stops::{Reason, Stop};

fn passed(rows: &[BenchEvent]) -> bool {
    let first = &rows[0];
    let task = first.task.strip_prefix("stub_").unwrap_or(&first.task);
    let actions = match task {
        "grounding" => &[Click, Click][..],
        "2048" => &[Shortcut; 4],
        "mail" | "chat" => &[TypeText, TypeText, Click],
        "order" | "deletion" => &[TypeText, Click, Click],
        _ => return false,
    };
    let form = !matches!(task, "grounding" | "2048");
    if first.run_id.len() != 32
        || !first.run_id.bytes().all(|c| c.is_ascii_hexdigit())
        || rows.windows(2).any(|pair| pair[0].t_ns > pair[1].t_ns)
    {
        return false;
    }
    let mut rows = rows.iter().peekable();
    let mut last_frame = 0;
    for (step, &action) in actions.iter().enumerate() {
        let commit = form && step + 1 == actions.len();
        let mut attempt = 0;
        loop {
            let Some(frame) = rows.peek().and_then(|r| r.frame_id) else {
                return false;
            };
            if frame <= last_frame {
                return false;
            }
            last_frame = frame;
            let mut events = std::iter::from_fn(|| {
                rows.next_if(|r| {
                    r.step == step as u32 && r.attempt == attempt && r.frame_id == Some(frame)
                })
                .map(|r| &r.event)
            })
            .peekable();
            if step == 0 && attempt == 0 && events.next() != Some(&SpeechEnd {}) {
                return false;
            }
            if events.next() != Some(&Observed {}) {
                return false;
            }
            if events.peek() == Some(&&FirstToken {}) {
                events.next();
            }
            if events.next() != Some(&ToolValidated { action }) {
                return false;
            }
            // Only an explicitly harmless failure before dispatch can be retried.
            if events.peek()
                == Some(&&StepFailed {
                    reason: FailureCode::TargetMiss,
                })
            {
                events.next();
                if attempt != 0 || action != Click || events.next().is_some() {
                    return false;
                }
                attempt += 1;
                continue;
            }
            if commit
                && (events.next() != Some(&ApprovalRequested {})
                    || events.next() != Some(&ApprovalResolved { approved: true }))
            {
                return false;
            }
            if events.next() != Some(&Dispatched {})
                || events.next() != Some(&EffectObserved {})
                || events.next().is_some()
            {
                return false;
            }
            break;
        }
    }
    rows.next().is_none()
}

/// Reserved in `docs/m0/CHA-10-protocol.md` before tuning. No two splits are ever pooled.
const SPLITS: [(&str, &[u64]); 4] = [
    ("dev-text", &[11001, 11002, 11003, 11004, 11005]),
    ("dev-spoken", &[11006, 11007]),
    ("held-out-text", &[48271, 60917, 73406, 81655, 95032]),
    ("held-out-spoken", &[27118, 39884, 56243]),
];
/// In the host's order, which is also the order a batch ends early in.
const TASKS: [&str; 6] = ["grounding", "2048", "mail", "chat", "order", "deletion"];
const STEPS_PER_SUITE: usize = 18;

fn refuse(message: &str) -> ExitCode {
    eprintln!("{message}");
    ExitCode::FAILURE
}

fn median_p95(mut v: Vec<u64>) -> String {
    v.sort_unstable();
    let ms = |ns: u64| ns as f64 / 1e6;
    match v.len() {
        0 => "n=0".into(),
        n => format!(
            "n={n} median={:.1}ms p95~={:.1}ms",
            ms((v[(n - 1) / 2] + v[n / 2]) / 2),
            ms(v[(n * 95).div_ceil(100) - 1])
        ),
    }
}

/// CHA-10 acceptance counts over every trial, and verified rate and frame age over passed ones.
fn acceptance(
    runs: &BTreeMap<String, Vec<BenchEvent>>,
    passed_runs: &[&str],
    planned_steps: usize,
) -> String {
    let all: Vec<BenchEvent> = runs.values().flatten().cloned().collect();
    let all = bench::summarize(&all);
    let (mut prep, mut fin, mut interference, mut first_try) = (0, 0, 0, 0);
    for rows in runs.values() {
        let form = !matches!(
            rows[0].task.trim_start_matches("stub_"),
            "grounding" | "2048"
        );
        for e in rows {
            match e.event {
                ApprovalRequested {} if form && e.step == 2 => fin += 1,
                ApprovalRequested {} => prep += 1,
                StepFailed {
                    reason:
                        FailureCode::PhysicalMouseTakeover
                        | FailureCode::PhysicalKeyInterrupt
                        | FailureCode::VadBargeIn
                        | FailureCode::EscapePressed,
                } => interference += 1,
                _ => {}
            }
        }
    }
    let (mut steps, mut active_ns, mut ages) = (0u64, 0u64, Vec::new());
    for run in passed_runs {
        let rows = &runs[*run];
        first_try += usize::from(rows.iter().all(|e| e.attempt == 0));
        let span = rows[rows.len() - 1].t_ns - rows[0].t_ns;
        active_ns += span.saturating_sub(bench::summarize(rows).human_wait_ns);
        let mut observed = 0;
        for e in rows {
            match e.event {
                Observed {} => observed = e.t_ns,
                Dispatched {} => ages.push(e.t_ns - observed),
                EffectObserved {} => steps += 1,
                _ => {}
            }
        }
    }
    let per_min = if active_ns == 0 {
        0.0
    } else {
        steps as f64 * 60e9 / active_ns as f64
    };
    format!(
        "acceptance first_try_trials={first_try} first_try_steps={}/{planned_steps} prep_prompts={prep} final_prompts={fin} interference={interference} invalid_dispatches={} unapproved_effects={} verified_steps={steps} actions_per_min={per_min:.1} frame_age {}",
        all.first_try_successes,
        all.invalid_dispatches,
        all.unapproved_effects,
        median_p95(ages)
    )
}

fn main() -> ExitCode {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let split = match args.iter().map(String::as_str).collect::<Vec<_>>()[..] {
        [] => None,
        ["--split", name, "--usage", path] if SPLITS.iter().any(|s| s.0 == name) => {
            let (name, reserved) = SPLITS.into_iter().find(|s| s.0 == name).unwrap();
            Some((name, reserved, path))
        }
        _ => {
            return refuse(
                "usage: mac_session [--split dev-text|dev-spoken|held-out-text|held-out-spoken --usage adapter.jsonl] < host.jsonl",
            );
        }
    };
    let mut input = String::new();
    if std::io::stdin().read_to_string(&mut input).is_err() {
        return ExitCode::FAILURE;
    }
    let Ok(events) = bench::parse_jsonl(&input) else {
        eprintln!("Invalid benchmark trace");
        return ExitCode::FAILURE;
    };
    let mut runs = BTreeMap::<String, Vec<BenchEvent>>::new();
    for e in events {
        runs.entry(e.run_id.clone()).or_default().push(e);
    }
    // A replay can end cleanly at a task boundary after the host was interrupted.
    // Validate the entire batch before publishing any timing distributions.
    let mut suites = BTreeMap::<u64, Vec<&str>>::new();
    let mut stub = None;
    for rows in runs.values() {
        let first = &rows[0];
        let name = first.task.strip_prefix("stub_").unwrap_or(&first.task);
        // Without a split, the original single-suite contract holds.
        let second_seed =
            split.is_none() && !suites.is_empty() && !suites.contains_key(&first.seed);
        let seen = suites.entry(first.seed).or_default();
        if *stub.get_or_insert(first.task.starts_with("stub_")) != first.task.starts_with("stub_")
            || !TASKS.contains(&name)
            || seen.contains(&name)
            || second_seed
            || rows
                .iter()
                .any(|e| e.task != first.task || e.seed != first.seed)
        {
            return refuse("Expected one run per task with a single seed and adapter mode");
        }
        seen.push(name);
    }
    // The host ends a batch at the first failed adapter reply. A split scores that suite,
    // counting its unrun tasks as failed trials, so a crash is reported and never rerun.
    let ended_early = |seed: u64, tasks: &[&str]| {
        let k = tasks.len();
        split.is_some()
            && TASKS[..k].iter().all(|t| tasks.contains(t))
            && runs.values().any(|r| {
                r[0].seed == seed
                    && r[0].task == TASKS[k - 1]
                    && matches!(r[r.len() - 1].event, StepFailed { .. })
            })
    };
    if suites.is_empty()
        || suites
            .iter()
            .any(|(seed, tasks)| tasks.len() != TASKS.len() && !ended_early(*seed, tasks))
    {
        return refuse("Incomplete Mac session");
    }
    let mut cost = None;
    if let Some((name, reserved, path)) = split {
        if stub == Some(true) {
            return refuse("Stub traces are not provider results");
        }
        if let Some(seed) = suites.keys().find(|s| !reserved.contains(s)) {
            return refuse(&format!("Seed {seed} is not reserved for the {name} split"));
        }
        let usage = std::fs::read_to_string(path)
            .map_err(|e| e.to_string())
            .and_then(|text| bench::parse_jsonl(&text).map_err(|e| e.to_string()));
        let Ok(usage) = usage else {
            return refuse("Invalid adapter trace");
        };
        let labels: BTreeSet<&str> = usage.iter().map(|e| e.task.as_str()).collect();
        let ids: BTreeSet<&str> = usage.iter().map(|e| e.run_id.as_str()).collect();
        let provider = match labels.into_iter().collect::<Vec<_>>()[..] {
            [label] if label.starts_with("m0:") && !label.starts_with("m0:mock") => label,
            _ => return refuse("Adapter trace must come from one non-mock provider"),
        };
        // Every host run, and only those, must have adapter events, so cost covers the batch.
        if !ids.iter().copied().eq(runs.keys().map(String::as_str)) {
            return refuse("Adapter trace runs do not match the host trace");
        }
        println!("split={name} suites={} provider={provider}", suites.len());
        let evidence = std::fs::read_to_string(stops::path(path)).unwrap_or_default();
        println!("{}", stop_report(&usage, &evidence));
        cost = Some(prefill::cache_report(&usage));
    }
    let total = runs.len();
    let mut accepted = Vec::new();
    let mut passed_runs = Vec::new();
    let mut failed_wait = 0;
    for (id, rows) in &runs {
        if passed(rows) {
            accepted.extend(rows.iter().cloned());
            passed_runs.push(id.as_str());
        } else {
            failed_wait += bench::summarize(rows).human_wait_ns;
        }
    }
    let passed_count = passed_runs.len();
    // A split's denominators are its reserved seeds, so a left-out batch still counts.
    let planned_suites = split.map_or(suites.len(), |(_, reserved, _)| reserved.len());
    let planned = TASKS.len() * planned_suites;
    if let Some((_, reserved, _)) = split {
        let missing: Vec<String> = reserved
            .iter()
            .filter(|s| !suites.contains_key(s))
            .map(u64::to_string)
            .collect();
        let missing = if missing.is_empty() {
            "none".into()
        } else {
            missing.join(",")
        };
        println!(
            "trials={planned} run={total} passed={passed_count} missing_seeds={missing} failed_wait_ns={failed_wait}"
        );
    } else {
        println!("trials={total} passed={passed_count} failed_wait_ns={failed_wait}");
    }
    let planned_steps = STEPS_PER_SUITE * planned_suites;
    println!("{}", acceptance(&runs, &passed_runs, planned_steps));
    if let Some(c) = cost {
        if c.unknown_cost_calls > 0 {
            println!(
                "cost=unknown ({} of {} calls)",
                c.unknown_cost_calls, c.calls
            );
        } else {
            let per_trial = c.cost_micro_usd / total as u64;
            println!(
                "cost_micro_usd={} per_trial={per_trial} calls={}",
                c.cost_micro_usd, c.calls
            );
        }
    }
    println!("Successful trials only\n{}", bench::summarize(&accepted));
    if passed_count == planned {
        ExitCode::SUCCESS
    } else {
        ExitCode::FAILURE
    }
}

// A null usage cost alone does not prove a subsequent observation was blocked.
fn stop_report(rows: &[BenchEvent], evidence: &str) -> String {
    let mut reasons = BTreeMap::new();
    for line in evidence.lines() {
        let Ok(stop) = serde_json::from_str::<Stop>(line) else {
            reasons.clear();
            break;
        };
        reasons
            .entry((stop.run_id, stop.frame_id, stop.t_ns))
            .and_modify(|r| *r = None)
            .or_insert(Some(stop.reason));
    }
    let [
        mut unknown,
        mut budget,
        mut png,
        mut scale,
        mut other,
        mut unclassified,
    ] = [0usize; 6];
    for row in rows {
        if !matches!(
            row.event,
            StepFailed {
                reason: FailureCode::SafetyBlocked
            }
        ) {
            continue;
        }
        let reason = row.frame_id.and_then(|frame| {
            reasons
                .remove(&(row.run_id.clone(), frame, row.t_ns))
                .flatten()
        });
        match reason {
            Some(Reason::UnknownCost) => unknown += 1,
            Some(Reason::BudgetReached) => budget += 1,
            Some(Reason::InvalidPng) => png += 1,
            Some(Reason::InvalidScale) => scale += 1,
            Some(Reason::InvalidAudio | Reason::MissingInstruction) => other += 1,
            None => unclassified += 1,
        }
    }
    format!(
        "adapter_blocks unknown_cost={unknown} budget_reached={budget} invalid_png={png} invalid_scale={scale} other={other} unclassified={unclassified}"
    )
}

#[test]
fn only_matching_explicit_evidence_classifies_blocks() {
    let row = BenchEvent {
        run_id: "r".into(),
        task: "m0:mock".into(),
        seed: 0,
        step: 0,
        attempt: 0,
        frame_id: Some(7),
        t_ns: 1,
        event: StepFailed {
            reason: FailureCode::SafetyBlocked,
        },
    };
    let unknown_usage = BenchEvent {
        event: Usage {
            call: bench::UsageCall::Complete,
            input_tokens: None,
            output_tokens: None,
            cache_read_tokens: None,
            cache_write_tokens: None,
            cost_micro_usd: None,
        },
        ..row.clone()
    };
    assert!(stop_report(&[unknown_usage, row.clone()], "").contains(
        "unknown_cost=0 budget_reached=0 invalid_png=0 invalid_scale=0 other=0 unclassified=1"
    ));
    // Same run and timestamp, but evidence from another frame.
    let wrong_frame = r#"{"run_id":"r","frame_id":8,"t_ns":1,"reason":"unknown_cost"}"#;
    assert_eq!(
        stop_report(std::slice::from_ref(&row), wrong_frame),
        "adapter_blocks unknown_cost=0 budget_reached=0 invalid_png=0 invalid_scale=0 other=0 unclassified=1"
    );
    let rows: Vec<_> = (1..=5)
        .map(|t_ns| BenchEvent {
            t_ns,
            ..row.clone()
        })
        .collect();
    let evidence = [
        "unknown_cost",
        "budget_reached",
        "invalid_png",
        "invalid_scale",
    ]
    .iter()
    .enumerate()
    .map(|(i, reason)| {
        serde_json::json!({
            "run_id":"r", "frame_id":7, "t_ns":i+1, "reason":reason
        })
        .to_string()
    })
    .collect::<Vec<_>>()
    .join("\n");
    assert_eq!(
        stop_report(&rows, &evidence),
        "adapter_blocks unknown_cost=1 budget_reached=1 invalid_png=1 invalid_scale=1 other=0 unclassified=1"
    );
    for missing in [
        String::new(),
        evidence.replace("\"r\"", "\"other\""),
        format!("{evidence}\n{evidence}"),
        format!("{evidence}\ninvalid"),
    ] {
        assert!(stop_report(&rows, &missing).ends_with("unclassified=5"));
    }
}
