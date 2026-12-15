//! Offline, test-only host policy for one proposed commitment per plan.
//! The monitor checks kind and timing. Only the host callback can approve.
//! Neither production wiring nor contact resolution is exercised here.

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
