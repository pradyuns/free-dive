//! Offline fixture bridge. One final synthetic utterance per line, no approval authority.
use fd_protocol::safety::ActionEffect;
use fd_safety::intent::{DriftReason, Heard, IntentMonitor, IntentVerdict, TextSource};
use std::io::{self, BufRead, Write};

fn classify(monitor: &mut IntentMonitor, at_ms: u64, text: &str) -> &'static str {
    if monitor.hear(TextSource::User, at_ms, text) != Ok(Heard::Applied) {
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
        IntentVerdict::Continue => "review",
        IntentVerdict::BlockDrift(DriftReason::NotRequested) => "prepare",
        _ => "hold",
    }
}

fn main() -> io::Result<()> {
    let mut monitor = IntentMonitor::new(0);
    let mut output = io::stdout().lock();
    for line in io::stdin().lock().lines() {
        let line = line?;
        let (time, text) = line.split_once('\t').ok_or(io::ErrorKind::InvalidData)?;
        let at_ms = time.parse().map_err(|_| io::ErrorKind::InvalidData)?;
        writeln!(output, "{}", classify(&mut monitor, at_ms, text))?;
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
