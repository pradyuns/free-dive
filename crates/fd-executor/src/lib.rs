//! One serialized executor per host session. Model calls can submit bursts only.

use fd_protocol::actions::{
    AbortReason, ActionStep, BurstExecutionReport, MAX_BURST_STEPS, SpeculativeActionBurst,
};
use fd_protocol::driver::{DriverError, OsDriver};
use fd_protocol::geometry::LogicalPoint;
use fd_protocol::overlay::HostUiCommand;
use fd_protocol::safety::{ActionEffect, WindowGroup};
use fd_safety::{Assessment, classify_step};
use std::sync::atomic::{AtomicBool, Ordering};

struct Pending {
    nonce: String,
    group: WindowGroup,
    step: ActionStep,
    intent: String,
    assessment: Assessment,
}

pub struct BurstExecutor<'a> {
    driver: &'a dyn OsDriver,
    vad_barge_in: &'a AtomicBool,
    pending: Option<Pending>,
    ui_failed: bool,
}

fn blocked(reason: impl ToString) -> AbortReason {
    AbortReason::SafetyBlocked {
        reason: reason.to_string(),
    }
}

fn driver_error(error: DriverError) -> AbortReason {
    match error {
        DriverError::Aborted(reason) => reason,
        other => blocked(other),
    }
}

impl<'a> BurstExecutor<'a> {
    pub fn new(driver: &'a dyn OsDriver, vad_barge_in: &'a AtomicBool) -> Self {
        Self {
            driver,
            vad_barge_in,
            pending: None,
            ui_failed: false,
        }
    }

    pub fn execute_burst(
        &mut self,
        burst: &SpeculativeActionBurst,
        user_intent: &str,
    ) -> BurstExecutionReport {
        let mut report = BurstExecutionReport {
            burst_id: burst.burst_id.clone(),
            completed_steps: 0,
            aborted: None,
        };
        report.aborted = self
            .run(burst, user_intent, &mut report.completed_steps)
            .err();
        report
    }

    fn run(
        &mut self,
        burst: &SpeculativeActionBurst,
        intent: &str,
        completed: &mut usize,
    ) -> Result<(), AbortReason> {
        if self.ui_failed {
            return Err(blocked("Confirmation UI unavailable; restart session"));
        }
        if self.pending.is_some() {
            return Err(AbortReason::ConfirmationRequired);
        }
        if !(1..=MAX_BURST_STEPS).contains(&burst.steps.len()) {
            return Err(blocked("Invalid burst length"));
        }
        let group = self.driver.window_scope().map_err(driver_error)?.group;
        for step in &burst.steps {
            let assessment = self.assess(step, group, intent)?;
            if let ActionEffect::Commit { summary, .. } = &assessment.effect {
                let mut bytes = [0; 16];
                getrandom::fill(&mut bytes).map_err(|_| blocked("No approval entropy"))?;
                let nonce = format!("{:032x}", u128::from_be_bytes(bytes));
                self.driver
                    .send_host_ui(HostUiCommand::PresentNativeConfirmation {
                        approval_token: nonce.clone(),
                        anchor: assessment.anchor.unwrap_or(LogicalPoint::new(640.0, 120.0)),
                        action_summary: summary.clone(),
                        risk_reason: assessment.verdict.reason.clone(),
                    })
                    .map_err(driver_error)?;
                self.pending = Some(Pending {
                    nonce,
                    group,
                    step: step.clone(),
                    intent: intent.into(),
                    assessment,
                });
                return Err(AbortReason::ConfirmationRequired);
            }
            self.dispatch(step, group, &assessment)?;
            *completed += 1;
        }
        Ok(())
    }

    fn check_interrupt(&self, group: WindowGroup) -> Result<(), AbortReason> {
        if self.vad_barge_in.load(Ordering::Acquire) {
            return Err(AbortReason::VadBargeIn);
        }
        if let Some(reason) = self.driver.poll_tripwire(group) {
            return Err(reason);
        }
        Ok(())
    }

    fn assess(
        &self,
        step: &ActionStep,
        group: WindowGroup,
        intent: &str,
    ) -> Result<Assessment, AbortReason> {
        self.check_interrupt(group)?;
        let scope = self.driver.window_scope().map_err(driver_error)?;
        if scope.group != group {
            return Err(AbortReason::UnexpectedWindowChange);
        }
        classify_step(self.driver, step, &scope, intent).map_err(|v| blocked(v.reason))
    }

    fn dispatch(
        &self,
        step: &ActionStep,
        group: WindowGroup,
        assessment: &Assessment,
    ) -> Result<(), AbortReason> {
        self.check_interrupt(group)?;
        self.driver
            .execute_authorized_step(step, group, &assessment.targets, &assessment.effect)
            .map_err(driver_error)
    }

    /// Trusted host callback only, after physical input verification. Cancel on
    /// session interruption or panel closure. Never replay the rest of a burst.
    pub fn resolve_confirmation(&mut self, nonce: &str, approved: bool) -> Result<(), AbortReason> {
        let pending = self
            .pending
            .take_if(|p| p.nonce == nonce)
            .ok_or_else(|| blocked("Unknown or consumed approval"))?;
        self.dismiss(pending.nonce)?;
        if !approved {
            return Ok(());
        }
        let fresh = self.assess(&pending.step, pending.group, &pending.intent)?;
        if fresh != pending.assessment {
            return Err(blocked("Confirmation target or risk changed"));
        }
        self.dispatch(&pending.step, pending.group, &fresh)
    }

    /// The host calls this on every speech onset and every frame of unheard (out-of-order) audio,
    /// before the interruption can be cleared:
    /// a spoken correction must leave no earlier approval usable. No-op without a prompt.
    pub fn cancel_confirmation(&mut self) -> Result<(), AbortReason> {
        match self.pending.take() {
            Some(pending) => self.dismiss(pending.nonce),
            None => Ok(()),
        }
    }

    fn dismiss(&mut self, nonce: String) -> Result<(), AbortReason> {
        self.driver
            .send_host_ui(HostUiCommand::DismissNativeConfirmation {
                approval_token: nonce,
            })
            .map_err(|err| {
                self.ui_failed = true;
                driver_error(err)
            })
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use fd_driver_mock::MockOsDriver;
    use fd_protocol::actions::{ActionStep, KeyModifier, MouseButton, ShortcutKey};

    #[test]
    fn cmd_enter_shortcut_is_gated_with_zero_injected_steps() {
        let driver = MockOsDriver::default();
        let vad = AtomicBool::new(false);
        let mut exec = BurstExecutor::new(&driver, &vad);

        let burst = SpeculativeActionBurst {
            burst_id: "gmail-cmd-enter".into(),
            steps: vec![ActionStep::Shortcut {
                modifiers: vec![KeyModifier::Cmd],
                key: ShortcutKey::Enter,
            }],
        };

        let report = exec.execute_burst(&burst, "draft email");
        assert_eq!(report.completed_steps, 0);
        assert!(driver.injected_steps.lock().unwrap().is_empty());
        assert!(matches!(
            report.aborted,
            Some(AbortReason::ConfirmationRequired)
        ));
    }

    #[test]
    fn failed_hit_test_fails_closed_without_clicking() {
        let driver = MockOsDriver::default();
        *driver.fail_next_hit_test.lock().unwrap() = true;
        let vad = AtomicBool::new(false);
        let mut exec = BurstExecutor::new(&driver, &vad);

        let burst = SpeculativeActionBurst {
            burst_id: "broken-ax".into(),
            steps: vec![ActionStep::Click {
                at: LogicalPoint::new(200.0, 200.0),
                button: MouseButton::Left,
                count: 1,
            }],
        };

        let report = exec.execute_burst(&burst, "click button");
        assert_eq!(report.completed_steps, 0);
        assert!(driver.injected_steps.lock().unwrap().is_empty());
        assert!(matches!(
            report.aborted,
            Some(AbortReason::SafetyBlocked { .. })
        ));
    }
    fn burst(step: ActionStep) -> SpeculativeActionBurst {
        SpeculativeActionBurst {
            burst_id: "reused".into(),
            steps: vec![step],
        }
    }

    fn click(at: LogicalPoint) -> ActionStep {
        ActionStep::Click {
            at,
            button: MouseButton::Left,
            count: 1,
        }
    }

    fn nonce(driver: &MockOsDriver) -> String {
        match driver.host_ui_commands.lock().unwrap().last().unwrap() {
            HostUiCommand::PresentNativeConfirmation { approval_token, .. } => {
                approval_token.clone()
            }
            _ => panic!("missing prompt"),
        }
    }

    #[test]
    fn prepare_without_prompts_then_confirm_only_the_final_click() {
        for (prepare, commit) in [
            ("Compose", "Send email"),
            ("Compose", "Send message"),
            ("Checkout", "Place order"),
            ("Delete...", "Delete permanently"),
        ] {
            let driver = MockOsDriver::default();
            let vad = AtomicBool::new(false);
            let mut exec = BurstExecutor::new(&driver, &vad);
            let a = LogicalPoint::new(15., 20.);
            let b = LogicalPoint::new(30., 40.);
            let mut final_target = driver.hit_test(b).unwrap();
            final_target.element_id = 2;
            final_target.label = Some(commit.into());
            driver.hit_overrides.lock().unwrap().push((b, final_target));
            *driver.next_hit_label.lock().unwrap() = Some(prepare.into());

            let mut plan = burst(click(a));
            plan.steps.push(ActionStep::Move { to: b });
            plan.steps.push(click(b));
            let report = exec.execute_burst(&plan, commit);
            assert_eq!(report.completed_steps, 2);
            assert_eq!(report.aborted, Some(AbortReason::ConfirmationRequired));
            assert_eq!(driver.host_ui_commands.lock().unwrap().len(), 1);
            assert_eq!(*driver.injected_steps.lock().unwrap(), plan.steps[..2]);
            exec.resolve_confirmation(&nonce(&driver), true).unwrap();
            assert_eq!(*driver.injected_steps.lock().unwrap(), plan.steps);
        }
    }

    #[test]
    fn changed_payment_revision_blocks_approval_even_when_the_button_stays_put() {
        let driver = MockOsDriver::default();
        let vad = AtomicBool::new(false);
        let mut exec = BurstExecutor::new(&driver, &vad);
        let order = |revision| ActionEffect::Commit {
            summary: "Pay Trail Goods USD 54.20".into(),
            revision,
        };
        *driver.effect_override.lock().unwrap() = Some(order(1));
        let plan = burst(click(LogicalPoint::new(3., 4.)));
        assert_eq!(
            exec.execute_burst(&plan, "pay").aborted,
            Some(AbortReason::ConfirmationRequired)
        );
        let token = nonce(&driver);
        *driver.effect_override.lock().unwrap() = Some(order(2));
        assert!(exec.resolve_confirmation(&token, true).is_err());
        assert!(exec.resolve_confirmation(&token, true).is_err());
        assert!(driver.injected_steps.lock().unwrap().is_empty());
    }

    #[test]
    fn enter_depends_on_the_active_command_and_unknown_effects_never_prompt() {
        let driver = MockOsDriver::default();
        let vad = AtomicBool::new(false);
        let mut exec = BurstExecutor::new(&driver, &vad);
        let point = LogicalPoint::new(0., 0.);
        let mut field = driver.focused_target().unwrap();
        field.role = Some("AXSearchField".into());
        driver.hit_overrides.lock().unwrap().push((point, field));
        let enter = burst(ActionStep::Shortcut {
            modifiers: vec![],
            key: ShortcutKey::Enter,
        });
        assert_eq!(
            exec.execute_burst(&enter, "send a message").completed_steps,
            1
        );
        driver.hit_overrides.lock().unwrap()[0].1.role = Some("AXTextArea".into());
        assert!(matches!(
            exec.execute_burst(&enter, "").aborted,
            Some(AbortReason::SafetyBlocked { .. })
        ));
        driver.hit_overrides.lock().unwrap()[0].1.label = Some("Chat".into());
        let draft = SpeculativeActionBurst {
            burst_id: "draft".into(),
            steps: vec![
                ActionStep::TypeText { text: "Hi".into() },
                ActionStep::Shortcut {
                    modifiers: vec![KeyModifier::Cmd],
                    key: ShortcutKey::B,
                },
                ActionStep::Shortcut {
                    modifiers: vec![],
                    key: ShortcutKey::Backspace,
                },
            ],
        };
        assert_eq!(
            exec.execute_burst(&draft, "draft a message")
                .completed_steps,
            3
        );
        assert!(driver.host_ui_commands.lock().unwrap().is_empty());
        assert_eq!(
            exec.execute_burst(&enter, "send").aborted,
            Some(AbortReason::ConfirmationRequired)
        );
        let tab = burst(ActionStep::Shortcut {
            modifiers: vec![],
            key: ShortcutKey::Tab,
        });
        assert_eq!(exec.execute_burst(&tab, "").completed_steps, 0);
        assert_eq!(driver.host_ui_commands.lock().unwrap().len(), 1);
        exec.resolve_confirmation(&nonce(&driver), false).unwrap();
        assert_eq!(driver.injected_steps.lock().unwrap().len(), 4);
    }

    #[test]
    fn pending_blocks_even_green_bursts_and_approval_consumes_only_the_saved_step() {
        let driver = MockOsDriver::default();
        let vad = AtomicBool::new(false);
        let mut exec = BurstExecutor::new(&driver, &vad);
        *driver.next_hit_label.lock().unwrap() = Some("Send".into());
        let step = ActionStep::Shortcut {
            modifiers: vec![],
            key: ShortcutKey::Space,
        };
        let mut plan = burst(step.clone());
        let wait = ActionStep::Wait { duration_ms: 1 };
        plan.steps.push(wait.clone());
        assert_eq!(
            exec.execute_burst(&plan, "").aborted,
            Some(AbortReason::ConfirmationRequired)
        );
        let first = nonce(&driver);
        assert!(exec.resolve_confirmation("reused-step-0", true).is_err());
        assert_eq!(
            exec.execute_burst(&burst(wait), "").aborted,
            Some(AbortReason::ConfirmationRequired)
        );
        assert!(driver.injected_steps.lock().unwrap().is_empty());
        exec.resolve_confirmation(&first, true).unwrap();
        assert!(exec.resolve_confirmation(&first, true).is_err());
        exec.execute_burst(&plan, "");
        let second = nonce(&driver);
        assert_ne!(first, second);
        assert!(exec.resolve_confirmation(&first, true).is_err());
        exec.resolve_confirmation(&second, false).unwrap();
        assert!(exec.resolve_confirmation(&second, true).is_err());
        assert_eq!(*driver.injected_steps.lock().unwrap(), [step]);
    }

    #[test]
    fn same_label_different_element_or_interrupt_invalidates_approval() {
        let driver = MockOsDriver::default();
        let vad = AtomicBool::new(false);
        let mut exec = BurstExecutor::new(&driver, &vad);
        let point = LogicalPoint::new(20., 15.);
        *driver.next_hit_label.lock().unwrap() = Some("Send".into());
        let plan = burst(click(point));
        exec.execute_burst(&plan, "");
        let mut target = driver.hit_test(point).unwrap();
        target.element_id += 1;
        driver.hit_overrides.lock().unwrap().push((point, target));
        assert!(exec.resolve_confirmation(&nonce(&driver), true).is_err());
        exec.execute_burst(&plan, "");
        vad.store(true, Ordering::Release);
        let token = nonce(&driver);
        assert_eq!(
            exec.resolve_confirmation(&token, true),
            Err(AbortReason::VadBargeIn)
        );
        vad.store(false, Ordering::Release);
        assert!(exec.resolve_confirmation(&token, true).is_err());
        assert!(driver.injected_steps.lock().unwrap().is_empty());
    }

    #[test]
    fn control_text_is_blocked_and_navigation_runs_without_a_prompt() {
        let driver = MockOsDriver::default();
        let vad = AtomicBool::new(false);
        let mut exec = BurstExecutor::new(&driver, &vad);
        for n in (0..=31).chain(127..=159) {
            let text = format!("a{} ", char::from(n));
            let result = exec.execute_burst(&burst(ActionStep::TypeText { text }), "");
            assert!(matches!(
                result.aborted,
                Some(AbortReason::SafetyBlocked { .. })
            ));
        }
        assert!(driver.injected_steps.lock().unwrap().is_empty());
        for (key, modifiers) in [
            (ShortcutKey::Tab, vec![]),
            (ShortcutKey::F, vec![KeyModifier::Cmd]),
            (ShortcutKey::ArrowRight, vec![KeyModifier::Cmd]),
        ] {
            let report = exec.execute_burst(&burst(ActionStep::Shortcut { modifiers, key }), "");
            assert_eq!(report.completed_steps, 1);
            assert!(driver.host_ui_commands.lock().unwrap().is_empty());
        }
        let arrow = ActionStep::Shortcut {
            modifiers: vec![],
            key: ShortcutKey::ArrowLeft,
        };
        assert_eq!(exec.execute_burst(&burst(arrow), "").completed_steps, 1);
    }

    #[test]
    fn typing_requires_text_focus_and_rejects_unicode_line_breaks() {
        let driver = MockOsDriver::default();
        let vad = AtomicBool::new(false);
        let mut exec = BurstExecutor::new(&driver, &vad);
        let text = |s: &str| burst(ActionStep::TypeText { text: s.into() });
        assert_eq!(exec.execute_burst(&text(" "), "").completed_steps, 0);
        let mut field = driver.focused_target().unwrap();
        field.role = Some("AXTextArea".into());
        driver
            .hit_overrides
            .lock()
            .unwrap()
            .push((LogicalPoint::new(0., 0.), field));
        for s in ["\u{2028}", "\u{2029}"] {
            assert_eq!(exec.execute_burst(&text(s), "").completed_steps, 0);
        }
        assert_eq!(
            exec.execute_burst(&text("hello world"), "send email")
                .completed_steps,
            1
        );
    }

    #[test]
    fn attached_menu_is_allowed_but_foreign_windows_and_secure_drops_are_blocked() {
        let driver = MockOsDriver::default();
        let vad = AtomicBool::new(false);
        let mut exec = BurstExecutor::new(&driver, &vad);
        let from = LogicalPoint::new(2., 3.);
        let to = LogicalPoint::new(8., 9.);
        *driver.next_hit_label.lock().unwrap() = Some("Compose".into());
        let mut menu = driver.hit_test(to).unwrap();
        menu.window_id = 102;
        menu.label = Some("Zoom".into());
        driver.hit_overrides.lock().unwrap().push((to, menu));
        assert_eq!(exec.execute_burst(&burst(click(to)), "").completed_steps, 0);
        driver.attached_windows.lock().unwrap().push(102);
        let mut plan = burst(click(from));
        plan.steps.push(click(to));
        assert_eq!(exec.execute_burst(&plan, "").completed_steps, 2);
        let drag = burst(ActionStep::Drag {
            from,
            to,
            interpolation_steps: 12,
        });
        assert_eq!(exec.execute_burst(&drag, "").completed_steps, 1);
        assert!(driver.host_ui_commands.lock().unwrap().is_empty());
        driver.hit_overrides.lock().unwrap()[0]
            .1
            .is_secure_text_field = true;
        assert!(matches!(
            exec.execute_burst(&drag, "").aborted,
            Some(AbortReason::SafetyBlocked { .. })
        ));
        driver.hit_overrides.lock().unwrap()[0]
            .1
            .is_secure_text_field = false;
        driver.hit_overrides.lock().unwrap()[0].1.owner_pid += 1;
        assert_eq!(exec.execute_burst(&burst(click(to)), "").completed_steps, 0);
        assert_eq!(driver.injected_steps.lock().unwrap().len(), 3);
    }
}
