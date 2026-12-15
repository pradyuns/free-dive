//! Fail-closed step-by-step action authorizer dispatching into the native host's cancellable HID queue.

use fd_protocol::actions::{
    AbortReason, BurstExecutionReport, MAX_BURST_STEPS, SpeculativeActionBurst,
};
use fd_protocol::driver::{DriverError, OsDriver};
use fd_protocol::geometry::LogicalPoint;
use fd_protocol::overlay::HostUiCommand;
use fd_protocol::safety::RiskTier;
use fd_safety::classify_step;
use std::sync::atomic::{AtomicBool, Ordering};

pub struct BurstExecutor<'a> {
    driver: &'a dyn OsDriver,
    vad_barge_in: &'a AtomicBool,
}

impl<'a> BurstExecutor<'a> {
    pub fn new(driver: &'a dyn OsDriver, vad_barge_in: &'a AtomicBool) -> Self {
        Self {
            driver,
            vad_barge_in,
        }
    }

    pub fn execute_burst(
        &self,
        burst: &SpeculativeActionBurst,
        user_intent: &str,
    ) -> BurstExecutionReport {
        if burst.steps.is_empty() || burst.steps.len() > MAX_BURST_STEPS {
            return BurstExecutionReport {
                burst_id: burst.burst_id.clone(),
                completed_steps: 0,
                aborted: Some(AbortReason::SafetyBlocked {
                    reason: format!(
                        "Burst step count {} outside allowed 1..={MAX_BURST_STEPS}",
                        burst.steps.len()
                    ),
                }),
            };
        }

        // Trusted host determines the authorized frontmost window — never the model.
        let expected_window_id = match self.driver.frontmost_window_id() {
            Ok(id) => id,
            Err(err) => {
                return BurstExecutionReport {
                    burst_id: burst.burst_id.clone(),
                    completed_steps: 0,
                    aborted: Some(AbortReason::SafetyBlocked {
                        reason: format!("Cannot resolve frontmost window: {err}"),
                    }),
                };
            }
        };

        let mut completed_steps = 0;

        for (idx, step) in burst.steps.iter().enumerate() {
            if self.vad_barge_in.load(Ordering::Relaxed) {
                return BurstExecutionReport {
                    burst_id: burst.burst_id.clone(),
                    completed_steps,
                    aborted: Some(AbortReason::VadBargeIn),
                };
            }

            if let Some(reason) = self.driver.poll_tripwire(expected_window_id) {
                return BurstExecutionReport {
                    burst_id: burst.burst_id.clone(),
                    completed_steps,
                    aborted: Some(reason),
                };
            }

            // Exhaustive fail-closed classification covering Click, Shortcut (e.g. Cmd+Enter),
            // TypeText (secure fields & newlines), Drag (both endpoints), Scroll, Move, and Wait.
            let (verdict, anchor_opt) =
                classify_step(self.driver, step, expected_window_id, user_intent);

            match verdict.tier {
                RiskTier::Green => {}
                RiskTier::Yellow => {
                    let approval_token = format!("{}-step-{idx}", burst.burst_id);
                    let anchor = anchor_opt.unwrap_or(LogicalPoint::new(640.0, 120.0));
                    if let Err(err) =
                        self.driver
                            .send_host_ui(HostUiCommand::PresentNativeConfirmation {
                                approval_token: approval_token.clone(),
                                anchor,
                                action_summary: format!("{step:?}"),
                                risk_reason: verdict.reason,
                            })
                    {
                        return BurstExecutionReport {
                            burst_id: burst.burst_id.clone(),
                            completed_steps,
                            aborted: Some(AbortReason::SafetyBlocked {
                                reason: format!(
                                    "Failed to present native confirmation panel: {err}"
                                ),
                            }),
                        };
                    }
                    return BurstExecutionReport {
                        burst_id: burst.burst_id.clone(),
                        completed_steps,
                        aborted: Some(AbortReason::ConfirmationRequired { approval_token }),
                    };
                }
                RiskTier::Red => {
                    return BurstExecutionReport {
                        burst_id: burst.burst_id.clone(),
                        completed_steps,
                        aborted: Some(AbortReason::SafetyBlocked {
                            reason: verdict.reason,
                        }),
                    };
                }
            }

            // Re-check tripwires immediately after AX lookup before dispatching to the host queue.
            if self.vad_barge_in.load(Ordering::Relaxed) {
                return BurstExecutionReport {
                    burst_id: burst.burst_id.clone(),
                    completed_steps,
                    aborted: Some(AbortReason::VadBargeIn),
                };
            }
            if let Some(reason) = self.driver.poll_tripwire(expected_window_id) {
                return BurstExecutionReport {
                    burst_id: burst.burst_id.clone(),
                    completed_steps,
                    aborted: Some(reason),
                };
            }

            match self.driver.execute_authorized_step(step, expected_window_id) {
                Ok(()) => completed_steps += 1,
                Err(DriverError::Aborted(reason)) => {
                    return BurstExecutionReport {
                        burst_id: burst.burst_id.clone(),
                        completed_steps,
                        aborted: Some(reason),
                    };
                }
                Err(err) => {
                    return BurstExecutionReport {
                        burst_id: burst.burst_id.clone(),
                        completed_steps,
                        aborted: Some(AbortReason::SafetyBlocked {
                            reason: err.to_string(),
                        }),
                    };
                }
            }
        }

        BurstExecutionReport {
            burst_id: burst.burst_id.clone(),
            completed_steps,
            aborted: None,
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use fd_driver_mock::MockOsDriver;
    use fd_protocol::actions::{ActionStep, KeyModifier, MouseButton};

    #[test]
    fn cmd_enter_shortcut_is_gated_with_zero_injected_steps() {
        let driver = MockOsDriver::default();
        let vad = AtomicBool::new(false);
        let exec = BurstExecutor::new(&driver, &vad);

        let burst = SpeculativeActionBurst {
            burst_id: "gmail-cmd-enter".into(),
            steps: vec![ActionStep::Shortcut {
                modifiers: vec![KeyModifier::Cmd],
                key: "Enter".into(),
            }],
        };

        let report = exec.execute_burst(&burst, "draft email");
        assert_eq!(report.completed_steps, 0);
        assert!(driver.injected_steps.lock().unwrap().is_empty());
        assert!(matches!(
            report.aborted,
            Some(AbortReason::ConfirmationRequired { .. })
        ));
    }

    #[test]
    fn failed_hit_test_fails_closed_without_clicking() {
        let driver = MockOsDriver::default();
        *driver.fail_next_hit_test.lock().unwrap() = true;
        let vad = AtomicBool::new(false);
        let exec = BurstExecutor::new(&driver, &vad);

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
}
