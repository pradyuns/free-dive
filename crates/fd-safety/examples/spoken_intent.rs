//! Local pilot bridge. One final utterance per line, no approval authority.
use fd_protocol::safety::ActionEffect;
use fd_safety::intent::{DriftReason, Heard, IntentMonitor, IntentVerdict, TextSource};
use std::io::{self, BufRead, Write};

fn classify(monitor: &mut IntentMonitor, at_ms: u64, text: &str) -> &'static str {
    let heard = monitor.hear(TextSource::User, at_ms, text);
    let navigation = heard == Ok(Heard::NoDirective) && {
        let lower = text.to_ascii_lowercase();
        let mut parts = lower.strip_suffix('.').unwrap_or(&lower).split(" then ");
        parts.clone().count() <= 4
            && parts.all(|s| matches!(s, "scroll down" | "scroll up" | "next tab" | "previous tab"))
    };
    if !navigation && heard != Ok(Heard::Applied) {
        return "hold";
    }
    let epoch = monitor.epoch();
    if monitor.assess(epoch, &ActionEffect::Reversible) != IntentVerdict::Continue {
        return "cancel";
    }
    let effect = ActionEffect::Commit {
        summary: "Send message".into(),
        revision: at_ms,
    };
    match monitor.assess(epoch, &effect) {
        IntentVerdict::BlockDrift(DriftReason::NotRequested) if navigation => "navigate",
        IntentVerdict::Continue if !navigation => "review",
        IntentVerdict::BlockDrift(DriftReason::NotRequested) => "prepare",
        _ => "hold",
    }
}

fn main() -> io::Result<()> {
    let mut monitor = IntentMonitor::new(0);
    let mut latest = 0;
    let mut output = io::stdout().lock();
    for line in io::stdin().lock().lines() {
        let line = line?;
        // Only the host can emit this record. Transcript lines always begin with a timestamp.
        if line == "pilot-v1" {
            writeln!(output, "ready")?;
            output.flush()?;
            continue;
        }
        if line == "new-target" {
            monitor = IntentMonitor::new(0);
            continue;
        }
        let (time, text) = line.split_once('\t').ok_or(io::ErrorKind::InvalidData)?;
        let at_ms = time.parse().map_err(|_| io::ErrorKind::InvalidData)?;
        let mut result = classify(&mut monitor, at_ms, text);
        if result == "navigate" && at_ms <= latest {
            result = "hold";
        }
        latest = latest.max(at_ms);
        writeln!(output, "{result}")?;
        output.flush()?;
    }
    Ok(())
}

#[test]
fn corrections_and_non_directives_cannot_reuse_review() {
    let mut monitor = IntentMonitor::new(0);
    for (i, (text, expected)) in [
        ("send a message", "review"),
        ("yes", "hold"),
        ("actually draft a reply", "prepare"),
        ("maybe send it", "hold"),
        ("cancel", "cancel"),
    ]
    .iter()
    .enumerate()
    {
        assert_eq!(classify(&mut monitor, i as u64 + 1, text), *expected);
    }
}

#[test]
fn only_exact_navigation_is_a_local_plan() {
    let mut m = IntentMonitor::new(0);
    assert_eq!(
        classify(&mut m, 1, "Scroll down then next tab."),
        "navigate"
    );
    for (n, input) in [
        "tap",
        "next tap",
        "maybe scroll up",
        "scroll down then",
        "next tab then next tab then next tab then next tab then next tab",
        "scroll up?",
    ]
    .iter()
    .enumerate()
    {
        assert_ne!(classify(&mut m, 2 + n as u64, input), "navigate");
    }
    assert_eq!(classify(&mut m, 10, "cancel"), "cancel");
    assert_ne!(classify(&mut m, 11, "scroll up"), "navigate");
}
