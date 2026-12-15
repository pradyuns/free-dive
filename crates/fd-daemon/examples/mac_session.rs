//! Mac fixture replay. Apply the stricter whole-command contract before CHA-4
//! computes milestone distributions, without changing other providers' reports.
#[allow(dead_code)]
#[path = "../src/bench.rs"]
mod bench;

use bench::{ActionKind::*, BenchEvent, EventKind::*, FailureCode};
use std::{collections::BTreeMap, io::Read, process::ExitCode};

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

fn main() -> ExitCode {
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
    let mut expected = vec!["grounding", "2048", "mail", "chat", "order", "deletion"];
    let mut batch = None;
    for rows in runs.values() {
        let first = &rows[0];
        let key = (first.seed, first.task.starts_with("stub_"));
        let name = first.task.strip_prefix("stub_").unwrap_or(&first.task);
        if *batch.get_or_insert(key) != key
            || !expected.contains(&name)
            || rows
                .iter()
                .any(|e| e.task != first.task || e.seed != first.seed)
        {
            eprintln!("Expected one run per task with a single seed and adapter mode");
            return ExitCode::FAILURE;
        }
        expected.retain(|&task| task != name);
    }
    if !expected.is_empty() {
        eprintln!("Incomplete Mac session");
        return ExitCode::FAILURE;
    }
    let total = runs.len();
    let mut passed_count = 0;
    let mut accepted = Vec::new();
    let mut failed_wait = 0;
    for rows in runs.into_values() {
        if passed(&rows) {
            accepted.extend(rows);
            passed_count += 1;
        } else {
            failed_wait += bench::summarize(&rows).human_wait_ns;
        }
    }
    println!("trials={total} passed={passed_count} failed_wait_ns={failed_wait}");
    println!("Successful trials only\n{}", bench::summarize(&accepted));
    if passed_count == total {
        ExitCode::SUCCESS
    } else {
        ExitCode::FAILURE
    }
}
