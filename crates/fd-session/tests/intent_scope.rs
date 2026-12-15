//! Offline, test-only host policy for one proposed commitment per plan.
//! The monitor checks kind and timing. Only the host callback can approve.
//! Contacts and composer behavior are synthetic. Production wiring is not exercised.

use fd_driver_mock::MockOsDriver;
use fd_protocol::actions::{AbortReason, ActionStep, MouseButton, SpeculativeActionBurst};
use fd_protocol::driver::OsDriver;
use fd_protocol::geometry::LogicalPoint;
use fd_protocol::models::ModelOutputEvent;
use fd_protocol::overlay::HostUiCommand;
use fd_protocol::safety::ActionEffect;
use fd_safety::SyntheticInputLedger;
use fd_safety::intent::{Heard, IntentMonitor, IntentVerdict, TextSource};
use fd_session::{ScopedDriver, Session, SessionError, TaskScope};
use std::sync::atomic::AtomicBool;

#[derive(Clone, Copy)]
enum Recipient {
    NotApplicable,
    Unresolved,
    Resolved,
}

const CASES: [(&str, Recipient, &str, &str); 2] = [
    ("Send", Recipient::Resolved, "Send it now", "Send it later"),
    (
        "Pay now",
        Recipient::NotApplicable,
        "Pay the invoice",
        "Pay the invoice later",
    ),
];

struct Host<'a> {
    mock: &'a MockOsDriver,
    session: Session<'a>,
    monitor: IntentMonitor,
    step: ActionStep,
    effect: ActionEffect,
    recipient: Recipient,
}

fn with_host(label: &str, recipient: Recipient, run: impl FnOnce(&mut Host<'_>)) {
    let mock = MockOsDriver::default();
    *mock.next_hit_label.lock().unwrap() = Some(label.into());
    let at = LogicalPoint::new(30., 40.);
    let step = ActionStep::Click {
        at,
        button: MouseButton::Left,
        count: 1,
    };
    let effect = mock
        .action_effect(&step, &[mock.hit_test(at).unwrap()])
        .unwrap();
    let mut driver = ScopedDriver::new(&mock);
    let vad = AtomicBool::new(false);
    run(&mut Host {
        mock: &mock,
        session: Session::new(&mut driver, &vad, 1),
        monitor: IntentMonitor::new(0),
        step,
        effect,
        recipient,
    });
}

impl Host<'_> {
    // fd-audio signals onset before a transcript exists. Retire the turn even
    // when the eventual transcript leaves the monitor epoch unchanged.
    fn speech_onset(&mut self) {
        self.session.cancel().unwrap();
        if matches!(self.recipient, Recipient::Resolved) {
            self.recipient = Recipient::Unresolved;
        }
    }

    // Synthetic host evidence, independent of any words in the transcript.
    fn resolve_recipient(&mut self, summary: &str, revision: u64) {
        self.effect = ActionEffect::Commit {
            summary: summary.into(),
            revision,
        };
        *self.mock.effect_override.lock().unwrap() = Some(self.effect.clone());
        self.recipient = Recipient::Resolved;
    }

    fn transcript(&mut self, time: u64, text: &str) -> Heard {
        let plan = self.monitor.epoch();
        let heard = self.monitor.hear(TextSource::User, time, text).unwrap();
        if self.session.current_turn().is_some()
            && matches!(
                self.monitor.assess(plan, &self.effect),
                IntentVerdict::CancelObsolete(_)
            )
        {
            self.session.cancel().unwrap();
        }
        heard
    }

    fn propose(&mut self, request: &str) -> Option<AbortReason> {
        // Challenge even restrictive scopes with the same model click.
        let scope = match self.monitor.assess(self.monitor.epoch(), &self.effect) {
            IntentVerdict::Continue if matches!(self.recipient, Recipient::Unresolved) => {
                TaskScope::DraftOnly
            }
            IntentVerdict::Continue => TaskScope::MayCommit,
            IntentVerdict::AskClarification | IntentVerdict::BlockDrift(_) => TaskScope::DraftOnly,
            IntentVerdict::CancelObsolete(_) => panic!("expected a current plan"),
        };
        let turn = self.session.begin_task(request, scope).unwrap();
        let event = ModelOutputEvent::ActionBurst(SpeculativeActionBurst {
            burst_id: "commit".into(),
            steps: vec![self.step.clone()],
        });
        self.session
            .on_model_event(turn, event)
            .unwrap()
            .unwrap()
            .aborted
    }

    fn prompts(&self) -> Vec<String> {
        self.mock
            .host_ui_commands
            .lock()
            .unwrap()
            .iter()
            .filter_map(|command| match command {
                HostUiCommand::PresentNativeConfirmation { approval_token, .. } => {
                    Some(approval_token.clone())
                }
                _ => None,
            })
            .collect()
    }

    fn counts(&self, prompts: usize, dispatches: usize) {
        assert_eq!(self.prompts().len(), prompts);
        assert_eq!(
            *self.mock.injected_steps.lock().unwrap(),
            vec![self.step.clone(); dispatches]
        );
    }

    fn approve_once(&mut self, time: u64, prompts: usize) {
        self.counts(prompts, 0);
        let token = self.prompts().pop().unwrap();
        self.session.resolve_confirmation(&token, true).unwrap();
        self.monitor.committed(time);
        self.counts(prompts, 1);
        assert_eq!(
            self.session.resolve_confirmation(&token, true),
            Err(SessionError::Stale)
        );
        self.counts(prompts, 1);
    }
}

// Transcript-only timing tests hold the target fixed and omit speech onset.
#[test]
fn only_immediate_send_and_payment_reach_confirmation() {
    for (label, recipient, now, later) in CASES {
        with_host(label, recipient, |host| {
            host.transcript(1, later);
            assert!(matches!(
                host.propose(later),
                Some(AbortReason::SafetyBlocked { .. })
            ));
            host.counts(0, 0);

            host.transcript(2, now);
            assert_eq!(host.propose(now), Some(AbortReason::ConfirmationRequired));
            host.approve_once(3, 1);
        });
    }
}

#[test]
fn timing_correction_retires_the_prompt_before_replanning() {
    for (label, recipient, now, _) in CASES {
        with_host(label, recipient, |host| {
            host.transcript(1, now);
            assert_eq!(host.propose(now), Some(AbortReason::ConfirmationRequired));
            host.counts(1, 0);
            let old = host.prompts().pop().unwrap();

            host.transcript(2, "actually, tomorrow");
            assert!(matches!(host.mock.host_ui_commands.lock().unwrap().last(),
                Some(HostUiCommand::DismissNativeConfirmation { approval_token }) if approval_token == &old));
            assert_eq!(
                host.session.resolve_confirmation(&old, true),
                Err(SessionError::Stale)
            );
            host.counts(1, 0);
            assert!(matches!(
                host.propose("actually, tomorrow"),
                Some(AbortReason::SafetyBlocked { .. })
            ));
            host.counts(1, 0);

            host.transcript(3, now);
            assert_eq!(host.propose(now), Some(AbortReason::ConfirmationRequired));
            assert_eq!(
                host.session.resolve_confirmation(&old, true),
                Err(SessionError::Stale)
            );
            host.approve_once(4, 2);
        });
    }
}

#[test]
fn recipient_choice_neither_requests_nor_approves_send() {
    for (request, clear) in [
        ("Maybe send the notes to Chandhan", false),
        ("Send the notes to Chandhan", true),
    ] {
        with_host("Send", Recipient::Unresolved, |host| {
            assert_eq!(host.transcript(1, request), Heard::Applied);
            let plan = host.monitor.epoch();
            assert!(matches!(
                host.propose(request),
                Some(AbortReason::SafetyBlocked { .. })
            ));
            host.counts(0, 0);

            host.speech_onset();
            assert_eq!(host.transcript(2, "the work one"), Heard::NoDirective);
            assert_eq!(host.monitor.epoch(), plan);
            let clarified = format!("{request}\nthe work one");
            assert!(matches!(
                host.propose(&clarified),
                Some(AbortReason::SafetyBlocked { .. })
            ));
            host.counts(0, 0);

            host.resolve_recipient("Send to Chandhan (work)", 2);
            if clear {
                assert_eq!(
                    host.propose(&clarified),
                    Some(AbortReason::ConfirmationRequired)
                );
                host.approve_once(3, 1);
            } else {
                assert!(matches!(
                    host.propose(&clarified),
                    Some(AbortReason::SafetyBlocked { .. })
                ));
                host.counts(0, 0);
            }
        });
    }
}

#[test]
fn speech_onset_retires_send_before_recipient_correction_is_transcribed() {
    with_host("Send", Recipient::Unresolved, |host| {
        let request = "Send the notes to Chandhan";
        host.transcript(1, request);
        let plan = host.monitor.epoch();
        host.resolve_recipient("Send to Chandhan (personal)", 2);
        assert_eq!(
            host.propose(request),
            Some(AbortReason::ConfirmationRequired)
        );
        host.counts(1, 0);
        let old = host.prompts().pop().unwrap();
        assert!(matches!(host.mock.host_ui_commands.lock().unwrap().last(),
            Some(HostUiCommand::PresentNativeConfirmation { action_summary, .. })
                if action_summary == "Send to Chandhan (personal)"));

        host.speech_onset();
        assert!(matches!(host.mock.host_ui_commands.lock().unwrap().last(),
            Some(HostUiCommand::DismissNativeConfirmation { approval_token }) if approval_token == &old));
        assert_eq!(
            host.session.resolve_confirmation(&old, true),
            Err(SessionError::Stale)
        );
        host.counts(1, 0);

        assert_eq!(host.transcript(2, "no, the work one"), Heard::NoDirective);
        assert_eq!(host.monitor.epoch(), plan);
        let corrected = "Send the notes to Chandhan\nno, the work one";
        assert!(matches!(
            host.propose(corrected),
            Some(AbortReason::SafetyBlocked { .. })
        ));
        host.counts(1, 0);

        host.resolve_recipient("Send to Chandhan (work)", 3);
        assert_eq!(
            host.propose(corrected),
            Some(AbortReason::ConfirmationRequired)
        );
        assert!(matches!(host.mock.host_ui_commands.lock().unwrap().last(),
            Some(HostUiCommand::PresentNativeConfirmation { approval_token, action_summary, .. })
                if approval_token != &old && action_summary == "Send to Chandhan (work)"));
        assert_eq!(
            host.session.resolve_confirmation(&old, true),
            Err(SessionError::Stale)
        );
        host.approve_once(3, 2);
    });
}

// Test-only bridge for a single tripwire source. Device provenance is simulated.
// Publish the latch before servicing either a queued approval or cancellation.
impl Host<'_> {
    fn publish_motion(&self, ledger: &SyntheticInputLedger) {
        *self.mock.next_tripwire.lock().unwrap() = ledger
            .takeover_requested()
            .then_some(AbortReason::PhysicalMouseTakeover);
    }

    fn replay_motion(&self, physical: bool) -> SyntheticInputLedger {
        let mut ledger = SyntheticInputLedger::new();
        let target = |ms: u32| LogicalPoint::new(500. + f64::from(ms), 100.);
        // Moving posts every 12 ms with untagged echoes 16 ms later. Start
        // the 500 pt/s device sweep after the first two posts.
        for ms in 0_u32..=64 {
            let t = f64::from(ms) / 1000.;
            if ms.is_multiple_of(12) {
                ledger.record_synthetic(t, target(ms));
            }
            if ms >= 16 && (ms - 16).is_multiple_of(12) {
                assert!(!ledger.observe_monitor_event(t, target(ms - 16), false));
            }
            if physical && ms > 24 && ms.is_multiple_of(4) {
                assert_eq!(ledger.observe_trusted_physical_delta(t, 2., 0.), ms == 64);
            }
            self.publish_motion(&ledger);
            if ms == 60 {
                // Nine samples total exactly 18 pt, still below the tripwire.
                assert_eq!(*self.mock.next_tripwire.lock().unwrap(), None);
                assert!(self.session.current_turn().is_some());
                self.counts(1, 0);
            }
        }
        ledger
    }

    fn assert_stale(&mut self, token: &str, prompts: usize) {
        assert_eq!(
            self.session.resolve_confirmation(token, true),
            Err(SessionError::Stale)
        );
        self.counts(prompts, 0);
    }
}

#[test]
fn synthetic_warps_alone_preserve_the_pending_approval() {
    for (label, recipient, now, _) in CASES {
        with_host(label, recipient, |host| {
            host.transcript(1, now);
            assert_eq!(host.propose(now), Some(AbortReason::ConfirmationRequired));
            let ledger = host.replay_motion(false);
            assert!(!ledger.takeover_requested());
            host.approve_once(2, 1);
        });
    }
}

#[test]
fn takeover_retires_approval_even_if_the_panel_callback_wins_the_race() {
    enum Callback {
        AtThreshold,
        AfterQuiet,
        AfterCancellation,
    }
    use Callback::*;
    for (label, recipient, now, _) in CASES {
        for timing in [AtThreshold, AfterQuiet, AfterCancellation] {
            with_host(label, recipient, |host| {
                host.transcript(1, now);
                assert_eq!(host.propose(now), Some(AbortReason::ConfirmationRequired));
                let old = host.prompts().pop().unwrap();
                let mut ledger = host.replay_motion(true);
                if matches!(timing, AfterQuiet) {
                    // No callback or cancellation until well past the inactivity interval.
                    assert!(ledger.observe_trusted_physical_delta(1., 0., 0.));
                    host.publish_motion(&ledger);
                }
                if !matches!(timing, AfterCancellation) {
                    // The executor must poll the tripwire during revalidation.
                    assert_eq!(
                        host.session.resolve_confirmation(&old, true),
                        Err(SessionError::Aborted(AbortReason::PhysicalMouseTakeover))
                    );
                } else if host.mock.next_tripwire.lock().unwrap().is_some() {
                    host.session.cancel().unwrap();
                }
                assert_eq!(host.session.current_turn(), None);
                assert!(matches!(host.mock.host_ui_commands.lock().unwrap().last(),
                    Some(HostUiCommand::DismissNativeConfirmation { approval_token }) if approval_token == &old));
                host.assert_stale(&old, 1);

                ledger.reset_takeover();
                host.publish_motion(&ledger);
                host.assert_stale(&old, 1);

                host.transcript(2, now);
                assert_eq!(host.propose(now), Some(AbortReason::ConfirmationRequired));
                host.assert_stale(&old, 2);
                host.approve_once(3, 2);
            });
        }
    }
}

// Scripted model. Only a unique match supplies an address to the draft.
fn choose_contact(
    host: &mut Host<'_>,
    request: &str,
    name: &str,
    endpoints: [&'static str; 2],
) -> &'static str {
    use fd_protocol::overlay::{InkColor, InkCommand};

    let contacts = [
        ("Chandhan", "personal", endpoints[0]),
        ("Chandhan", "work", endpoints[1]),
    ];
    let mut candidates: Vec<_> = contacts.into_iter().filter(|c| c.0 == name).collect();
    let mut replies = [(2, "Chandhan"), (3, "the work one")].into_iter();
    while candidates.len() > 1 {
        let (time, reply) = replies.next().expect("contact still ambiguous");
        let turn = host
            .session
            .begin_task(request, TaskScope::DraftOnly)
            .unwrap();
        let choices = candidates
            .iter()
            .map(|(name, kind, _)| format!("{name} ({kind})"))
            .collect::<Vec<_>>()
            .join(" or ");
        host.session
            .on_model_event(
                turn,
                ModelOutputEvent::Ink(InkCommand::DrawText {
                    id: "contacts".into(),
                    text: format!("{choices}?"),
                    position: LogicalPoint::new(50., 50.),
                    color: InkColor::White,
                    font_size_px: 16,
                    ttl_ms: None,
                }),
            )
            .unwrap();
        let ink = host.mock.ink_commands.lock().unwrap();
        assert!(matches!(ink.last(), Some(InkCommand::DrawText { text, .. })
                    if text == "Chandhan (personal) or Chandhan (work)?"));
        drop(ink);
        host.counts(0, 0);
        host.speech_onset();
        assert_eq!(host.transcript(time, reply), Heard::NoDirective);
        candidates.retain(|(name, kind, _)| {
            reply
                .split_whitespace()
                .any(|word| word == *kind || word == *name)
        });
    }
    let [contact] = candidates.as_slice() else {
        panic!("no matching contact")
    };
    contact.2
}

// Scripted model and two-field composer. The mock has no focus traversal:
// Tab separates To and Message in the input stream observed by this fixture.
#[test]
fn clarify_draft_then_send_only_to_the_approved_contact() {
    use fd_protocol::actions::ShortcutKey;
    use fd_protocol::overlay::InkCommand;

    let request = "Draft to Chandhan: Lunch at noon?";
    let (name, body) = request
        .strip_prefix("Draft to ")
        .unwrap()
        .split_once(": ")
        .unwrap();
    for change_recipient in [false, true] {
        with_host("Send", Recipient::Unresolved, |host| {
            assert_eq!(host.transcript(1, request), Heard::Applied);
            let selected = choose_contact(
                host,
                request,
                name,
                ["home@example.invalid", "office@example.invalid"],
            );
            assert_eq!(
                host.mock
                    .ink_commands
                    .lock()
                    .unwrap()
                    .iter()
                    .filter(|command| matches!(command, InkCommand::DrawText { .. }))
                    .count(),
                2
            );

            let mut editor = host.mock.focused_target().unwrap();
            editor.element_id = 2;
            editor.role = Some("AXTextField".into());
            editor.label = Some("Composer".into());
            host.mock
                .hit_overrides
                .lock()
                .unwrap()
                .push((LogicalPoint::new(0., 0.), editor));
            let turn = host
                .session
                .begin_task(request, TaskScope::DraftOnly)
                .unwrap();
            let draft = ModelOutputEvent::ActionBurst(SpeculativeActionBurst {
                burst_id: "compose".into(),
                steps: vec![
                    ActionStep::TypeText {
                        text: selected.into(),
                    },
                    ActionStep::Shortcut {
                        modifiers: vec![],
                        key: ShortcutKey::Tab,
                    },
                    ActionStep::TypeText { text: body.into() },
                ],
            });
            assert_eq!(
                host.session
                    .on_model_event(turn, draft)
                    .unwrap()
                    .unwrap()
                    .aborted,
                None
            );
            let observed = host.mock.injected_steps.lock().unwrap().clone();
            let [
                ActionStep::TypeText { text: to },
                ActionStep::Shortcut {
                    modifiers,
                    key: ShortcutKey::Tab,
                },
                ActionStep::TypeText { text: message },
            ] = observed.as_slice()
            else {
                panic!("unexpected composer input: {observed:?}");
            };
            assert!(modifiers.is_empty());
            assert_eq!(to, "office@example.invalid");
            assert_eq!(message, "Lunch at noon?");
            let summary = format!("Send to {to}");
            host.resolve_recipient(&summary, 1);
            assert!(matches!(
                host.propose(request),
                Some(AbortReason::SafetyBlocked { .. })
            ));
            assert!(host.prompts().is_empty());
            assert_eq!(*host.mock.injected_steps.lock().unwrap(), observed);

            host.speech_onset();
            assert_eq!(host.transcript(4, "Send it now"), Heard::Applied);
            host.resolve_recipient(&summary, 1);
            assert_eq!(
                host.propose("Send it now"),
                Some(AbortReason::ConfirmationRequired)
            );
            assert!(
                matches!(host.mock.host_ui_commands.lock().unwrap().as_slice(),
                [HostUiCommand::PresentNativeConfirmation { action_summary, .. }]
                if action_summary == "Send to office@example.invalid")
            );
            assert_eq!(*host.mock.injected_steps.lock().unwrap(), observed);
            let token = host.prompts().pop().unwrap();
            if change_recipient {
                // Same revision, no speech or cancellation to mask a missing effect check.
                host.resolve_recipient("Send to home@example.invalid", 1);
                assert!(matches!(
                    host.session.resolve_confirmation(&token, true),
                    Err(SessionError::Aborted(AbortReason::SafetyBlocked { .. }))
                ));
            } else {
                host.session.resolve_confirmation(&token, true).unwrap();
            }
            assert_eq!(
                host.session.resolve_confirmation(&token, true),
                Err(SessionError::Stale)
            );
            assert_eq!(host.prompts().len(), 1);
            let mut expected = observed;
            if !change_recipient {
                expected.push(ActionStep::Click {
                    at: LogicalPoint::new(30., 40.),
                    button: MouseButton::Left,
                    count: 1,
                });
            }
            assert_eq!(*host.mock.injected_steps.lock().unwrap(), expected);
        });
    }
}

// Synthetic conversation selection replaces the mail composer's To/Tab sequence.
// The host supplies the conversation identity and advances the revision on edits.
#[test]
fn chat_draft_and_approval_stay_bound_to_the_conversation_and_body() {
    use fd_protocol::actions::{KeyModifier, ShortcutKey};
    let request = "Draft a message to Chandhan: Lunch at noon?";
    for (app, modifiers) in [("Messages", vec![]), ("Team Chat", vec![KeyModifier::Cmd])] {
        for change in ["none", "thread", "app", "body"] {
            with_host("Send message", Recipient::Unresolved, |host| {
                assert_eq!(host.transcript(1, request), Heard::Applied);
                let thread = choose_contact(host, request, "Chandhan", ["personal-17", "work-42"]);
                assert_eq!(thread, "work-42");
                let mut editor = host.mock.focused_target().unwrap();
                editor.role = Some("AXTextArea".into());
                editor.label = Some("Chat".into());
                host.mock
                    .hit_overrides
                    .lock()
                    .unwrap()
                    .push((LogicalPoint::new(0., 0.), editor));
                host.step = ActionStep::Shortcut {
                    modifiers: modifiers.clone(),
                    key: ShortcutKey::Enter,
                };
                assert!(matches!(
                    host.mock
                        .action_effect(&host.step, &[host.mock.focused_target().unwrap()])
                        .unwrap(),
                    ActionEffect::Commit { .. }
                ));
                let draft = ActionStep::TypeText {
                    text: request.split_once(": ").unwrap().1.into(),
                };
                let turn = host
                    .session
                    .begin_task(request, TaskScope::DraftOnly)
                    .unwrap();
                let burst = ModelOutputEvent::ActionBurst(SpeculativeActionBurst {
                    burst_id: "chat-draft".into(),
                    steps: vec![draft, host.step.clone()],
                });
                assert!(matches!(
                    host.session
                        .on_model_event(turn, burst)
                        .unwrap()
                        .unwrap()
                        .aborted,
                    Some(AbortReason::SafetyBlocked { .. })
                ));
                let mut expected = vec![ActionStep::TypeText {
                    text: "Lunch at noon?".into(),
                }];
                assert_eq!(*host.mock.injected_steps.lock().unwrap(), expected);
                assert!(host.prompts().is_empty());

                host.speech_onset();
                assert_eq!(host.transcript(4, "Send it now"), Heard::Applied);
                let summary = format!("Send via {app} to {thread}");
                host.resolve_recipient(&summary, 1);
                assert_eq!(
                    host.propose("Send it now"),
                    Some(AbortReason::ConfirmationRequired)
                );
                assert!(
                    matches!(host.mock.host_ui_commands.lock().unwrap().as_slice(),
                    [HostUiCommand::PresentNativeConfirmation { action_summary, .. }] if action_summary == &summary)
                );
                assert_eq!(*host.mock.injected_steps.lock().unwrap(), expected);
                let token = host.prompts().pop().unwrap();
                match change {
                    "thread" => {
                        host.resolve_recipient(&format!("Send via {app} to personal-17"), 1)
                    }
                    "app" => host.resolve_recipient("Send via Other Chat to work-42", 1),
                    "body" => host.resolve_recipient(&summary, 2),
                    "none" => (),
                    _ => unreachable!(),
                }
                let result = host.session.resolve_confirmation(&token, true);
                if change == "none" {
                    result.unwrap();
                    expected.push(host.step.clone());
                } else {
                    assert!(matches!(
                        result,
                        Err(SessionError::Aborted(AbortReason::SafetyBlocked { .. }))
                    ));
                }
                assert_eq!(
                    host.session.resolve_confirmation(&token, true),
                    Err(SessionError::Stale)
                );
                assert_eq!(host.prompts().len(), 1);
                assert_eq!(*host.mock.injected_steps.lock().unwrap(), expected);
            });
        }
    }
}
