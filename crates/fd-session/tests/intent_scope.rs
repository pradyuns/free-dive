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

const CASES: [(&str, &str, &str); 2] = [
    ("Send", "Send it now", "Send it later"),
    ("Pay now", "Pay the invoice", "Pay the invoice later"),
];

struct Host<'a> {
    mock: &'a MockOsDriver,
    session: Session<'a>,
    monitor: IntentMonitor,
    step: ActionStep,
    effect: ActionEffect,
}

fn with_host(label: &str, run: impl FnOnce(&mut Host<'_>)) {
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
    });
}

impl Host<'_> {
    fn hear(&mut self, time: u64, text: &str) -> Heard {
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

#[test]
fn only_immediate_send_and_payment_reach_confirmation() {
    for (label, now, later) in CASES {
        with_host(label, |host| {
            host.hear(1, later);
            assert!(matches!(
                host.propose(later),
                Some(AbortReason::SafetyBlocked { .. })
            ));
            host.counts(0, 0);

            host.hear(2, now);
            assert_eq!(host.propose(now), Some(AbortReason::ConfirmationRequired));
            host.approve_once(3, 1);
        });
    }
}

#[test]
fn timing_correction_retires_the_prompt_before_replanning() {
    for (label, now, _) in CASES {
        with_host(label, |host| {
            host.hear(1, now);
            assert_eq!(host.propose(now), Some(AbortReason::ConfirmationRequired));
            host.counts(1, 0);
            let old = host.prompts().pop().unwrap();

            host.hear(2, "actually, tomorrow");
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

            host.hear(3, now);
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
    fn choose_work(host: &mut Host<'_>, time: u64, request: &str) -> Option<AbortReason> {
        assert_eq!(host.hear(time, request), Heard::Applied);
        let plan = host.monitor.epoch();
        assert_eq!(host.hear(time + 1, "the work one"), Heard::NoDirective);
        assert_eq!(host.monitor.epoch(), plan);
        host.propose(&format!("{request}\nthe work one"))
    }

    with_host("Send", |host| {
        assert!(matches!(
            choose_work(host, 1, "Maybe send the notes to Chandhan"),
            Some(AbortReason::SafetyBlocked { .. })
        ));
        host.counts(0, 0);
        assert_eq!(
            choose_work(host, 3, "Send the notes to Chandhan"),
            Some(AbortReason::ConfirmationRequired)
        );
        host.approve_once(5, 1);
    });
}
