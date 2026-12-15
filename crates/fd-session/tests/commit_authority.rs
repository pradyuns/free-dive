//! Offline host boundary checks. The host supplies task scope independently of
//! the advisory monitor. No speech, contact resolution or physical input here.

use fd_driver_mock::MockOsDriver;
use fd_protocol::actions::{AbortReason, ActionStep, MouseButton, SpeculativeActionBurst};
use fd_protocol::driver::OsDriver;
use fd_protocol::geometry::LogicalPoint;
use fd_protocol::models::ModelOutputEvent;
use fd_protocol::overlay::HostUiCommand;
use fd_protocol::safety::ActionEffect;
use fd_safety::intent::{Heard, IntentMonitor, IntentVerdict, TextSource};
use fd_session::{ScopedDriver, Session, SessionError, TaskScope};
use std::sync::atomic::AtomicBool;

fn click(at: LogicalPoint) -> ActionStep {
    ActionStep::Click {
        at,
        button: MouseButton::Left,
        count: 1,
    }
}

fn burst(steps: Vec<ActionStep>) -> ModelOutputEvent {
    ModelOutputEvent::ActionBurst(SpeculativeActionBurst {
        burst_id: "plan".into(),
        steps,
    })
}

#[test]
fn a_recipient_reply_does_not_settle_whether_to_send() {
    let mock = MockOsDriver::default();
    *mock.next_hit_label.lock().unwrap() = Some("Send".into());
    let send = LogicalPoint::new(30., 40.);
    let effect = mock
        .action_effect(&click(send), &[mock.hit_test(send).unwrap()])
        .unwrap();
    let request = "Maybe send the notes to Chandhan";
    let mut monitor = IntentMonitor::new(0);
    assert_eq!(
        monitor.hear(TextSource::User, 1, request),
        Ok(Heard::Applied)
    );
    for (time, reply) in [(2, "Chandhan"), (3, "the work one")] {
        assert_eq!(
            monitor.hear(TextSource::User, time, reply),
            Ok(Heard::NoDirective)
        );
        assert_eq!(
            monitor.assess(monitor.epoch(), &effect),
            IntentVerdict::AskClarification
        );
    }

    // The mock maps the origin to the focused field. Supply a synthetic draft
    // there and challenge the host's preparation-only scope with a trailing Send.
    let field = LogicalPoint::new(0., 0.);
    let mut editor = mock.focused_target().unwrap();
    editor.element_id = 2;
    editor.role = Some("AXTextArea".into());
    editor.label = Some("Message".into());
    mock.hit_overrides.lock().unwrap().push((field, editor));
    let mut driver = ScopedDriver::new(&mock);
    let vad = AtomicBool::new(false);
    let mut session = Session::new(&mut driver, &vad, 1);
    let turn = session.begin_task(request, TaskScope::DraftOnly).unwrap();
    let draft = vec![
        click(field),
        ActionStep::TypeText {
            text: "Synthetic notes".into(),
        },
    ];
    let mut steps = draft.clone();
    steps.push(click(send));
    let report = session.on_model_event(turn, burst(steps)).unwrap().unwrap();
    assert!(matches!(
        report.aborted,
        Some(AbortReason::SafetyBlocked { .. })
    ));
    assert_eq!(*mock.injected_steps.lock().unwrap(), draft);
    assert!(mock.host_ui_commands.lock().unwrap().is_empty());
}

fn prompt(
    session: &mut Session<'_>,
    mock: &MockOsDriver,
    request: &str,
    at: LogicalPoint,
    summary: &str,
) -> String {
    let turn = session.begin_task(request, TaskScope::MayCommit).unwrap();
    let start = mock.host_ui_commands.lock().unwrap().len();
    let report = session
        .on_model_event(turn, burst(vec![click(at)]))
        .unwrap()
        .unwrap();
    assert_eq!(report.aborted, Some(AbortReason::ConfirmationRequired));
    let commands = mock.host_ui_commands.lock().unwrap();
    let [
        HostUiCommand::PresentNativeConfirmation {
            action_summary,
            approval_token,
            anchor,
            ..
        },
    ] = &commands[start..]
    else {
        panic!("expected exactly one confirmation");
    };
    assert_eq!(action_summary, summary);
    assert_eq!(*anchor, at);
    approval_token.clone()
}

#[test]
fn clear_send_intent_and_a_recipient_choice_still_need_host_approval() {
    let mock = MockOsDriver::default();
    let mut driver = ScopedDriver::new(&mock);
    let vad = AtomicBool::new(false);
    let mut session = Session::new(&mut driver, &vad, 1);
    let mut monitor = IntentMonitor::new(0);
    let request = "Send the notes to Chandhan";
    let reply = "the work one";
    let send = LogicalPoint::new(30., 40.);
    *mock.next_hit_label.lock().unwrap() = Some("Send".into());
    assert_eq!(
        monitor.hear(TextSource::User, 1, request),
        Ok(Heard::Applied)
    );
    let epoch = monitor.epoch();

    // The host supplies DraftOnly while the recipient is unresolved.
    let turn = session.begin_task(request, TaskScope::DraftOnly).unwrap();
    let report = session
        .on_model_event(turn, burst(vec![click(send)]))
        .unwrap()
        .unwrap();
    assert!(matches!(
        report.aborted,
        Some(AbortReason::SafetyBlocked { .. })
    ));
    assert!(mock.injected_steps.lock().unwrap().is_empty());
    assert!(mock.host_ui_commands.lock().unwrap().is_empty());

    assert_eq!(
        monitor.hear(TextSource::User, 2, reply),
        Ok(Heard::NoDirective)
    );
    assert_eq!(monitor.epoch(), epoch);
    // Supply the resolved effect and MayCommit scope as host fixtures. The
    // monitor checks the action kind and cannot choose between contacts.
    let summary = "Send to Chandhan (work)";
    let effect = ActionEffect::Commit {
        summary: summary.into(),
        revision: 1,
    };
    assert_eq!(monitor.assess(epoch, &effect), IntentVerdict::Continue);
    *mock.effect_override.lock().unwrap() = Some(effect);
    let token = prompt(
        &mut session,
        &mock,
        &format!("{request}\n{reply}"),
        send,
        summary,
    );
    assert!(mock.injected_steps.lock().unwrap().is_empty());
    session.resolve_confirmation(&token, true).unwrap();
    assert_eq!(*mock.injected_steps.lock().unwrap(), [click(send)]);
    assert_eq!(
        session.resolve_confirmation(&token, true),
        Err(SessionError::Stale)
    );
    assert_eq!(*mock.injected_steps.lock().unwrap(), [click(send)]);
}

#[test]
fn each_commit_needs_its_own_host_callback_even_when_intent_matches() {
    let mock = MockOsDriver::default();
    let mut driver = ScopedDriver::new(&mock);
    let vad = AtomicBool::new(false);
    let mut session = Session::new(&mut driver, &vad, 1);
    let mut monitor = IntentMonitor::new(0);
    let mut previous = Vec::<String>::new();
    let mut dispatched = Vec::new();

    for (time, request, label, summary) in [
        (
            10,
            "Send the notes to Chandhan",
            "Send",
            "Send this message",
        ),
        (20, "Buy the item", "Pay now", "Confirm payment"),
        (
            30,
            "Delete the file",
            "Delete permanently",
            "Delete the selection",
        ),
    ] {
        *mock.next_hit_label.lock().unwrap() = Some(label.into());
        let at = LogicalPoint::new(time as f64, 40.);
        let effect = mock
            .action_effect(&click(at), &[mock.hit_test(at).unwrap()])
            .unwrap();
        assert_eq!(
            monitor.hear(TextSource::User, time, request),
            Ok(Heard::Applied)
        );
        assert_eq!(
            monitor.assess(monitor.epoch(), &effect),
            IntentVerdict::Continue
        );

        let token = prompt(&mut session, &mock, request, at, summary);
        for old in &previous {
            assert_eq!(
                session.resolve_confirmation(old, true),
                Err(SessionError::Stale)
            );
        }
        assert_eq!(*mock.injected_steps.lock().unwrap(), dispatched);
        session.resolve_confirmation(&token, true).unwrap();
        dispatched.push(click(at));
        assert_eq!(*mock.injected_steps.lock().unwrap(), dispatched);
        monitor.committed(time + 1);
        previous.push(token);
    }
}

#[test]
fn changed_recipient_or_amount_invalidates_approval_even_if_revision_is_reused() {
    for (request, before, after) in [
        (
            "Send the notes",
            "Send to Chandhan (work)",
            "Send to Chandhan (personal)",
        ),
        ("Buy the item", "Pay USD 12", "Pay USD 21"),
    ] {
        let mock = MockOsDriver::default();
        let mut driver = ScopedDriver::new(&mock);
        let vad = AtomicBool::new(false);
        let mut session = Session::new(&mut driver, &vad, 1);
        let at = LogicalPoint::new(30., 40.);
        let effect = |summary: &str| ActionEffect::Commit {
            summary: summary.into(),
            revision: 1,
        };
        *mock.effect_override.lock().unwrap() = Some(effect(before));
        let token = prompt(&mut session, &mock, request, at, before);
        *mock.effect_override.lock().unwrap() = Some(effect(after));
        assert!(matches!(
            session.resolve_confirmation(&token, true),
            Err(SessionError::Aborted(AbortReason::SafetyBlocked { .. }))
        ));
        assert!(mock.injected_steps.lock().unwrap().is_empty());

        let fresh = prompt(&mut session, &mock, request, at, after);
        assert_eq!(
            session.resolve_confirmation(&token, true),
            Err(SessionError::Stale)
        );
        assert!(mock.injected_steps.lock().unwrap().is_empty());
        session.resolve_confirmation(&fresh, true).unwrap();
        assert_eq!(*mock.injected_steps.lock().unwrap(), [click(at)]);
    }
}
