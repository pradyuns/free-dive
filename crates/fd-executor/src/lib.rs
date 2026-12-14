//! Guarded Speculative Action Burst Executor (3-8 steps @ `5-15 ms/step` with `<1 ms` tripwires).

use fd_protocol::actions::{
    AbortReason, ActionStep, BurstExecutionReport, SpeculativeActionBurst,
};
use fd_protocol::driver::OsDriver;
use fd_protocol::overlay::OverlayCommand;
use fd_protocol::safety::RiskTier;
use fd_safety::classify_hit_target;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::Duration;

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
        let mut completed_steps = 0;

        for (idx, step) in burst.steps.iter().enumerate() {
            if self.vad_barge_in.load(Ordering::Relaxed) {
                return BurstExecutionReport {
                    burst_id: burst.burst_id.clone(),
                    completed_steps,
                    aborted: Some(AbortReason::VadBargeIn),
                };
            }

            if let Some(reason) = self.driver.poll_tripwire(burst.expected_window_id) {
                return BurstExecutionReport {
                    burst_id: burst.burst_id.clone(),
                    completed_steps,
                    aborted: Some(reason),
                };
            }

            if let ActionStep::Click { at, .. } = step
                && let Ok(target) = self.driver.hit_test(*at)
            {
                let verdict = classify_hit_target(&target, user_intent);
                match verdict.tier {
                    RiskTier::Green => {}
                    RiskTier::Yellow => {
                        let request_id = format!("{}-step-{idx}", burst.burst_id);
                        let _ = self.driver.send_overlay(OverlayCommand::ShowConfirmPill {
                            request_id: request_id.clone(),
                            anchor: *at,
                            action_summary: target
                                .label
                                .unwrap_or_else(|| "Confirm action".to_string()),
                            risk_reason: verdict.reason,
                        });
                        return BurstExecutionReport {
                            burst_id: burst.burst_id.clone(),
                            completed_steps,
                            aborted: Some(AbortReason::ConfirmationRequired { request_id }),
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
            }

            if let Err(err) = self.driver.inject_step(step) {
                return BurstExecutionReport {
                    burst_id: burst.burst_id.clone(),
                    completed_steps,
                    aborted: Some(AbortReason::SafetyBlocked {
                        reason: err.to_string(),
                    }),
                };
            }

            completed_steps += 1;
            if burst.inter_step_delay_ms > 0 && idx + 1 < burst.steps.len() {
                std::thread::sleep(Duration::from_millis(burst.inter_step_delay_ms));
            }
        }

        BurstExecutionReport {
            burst_id: burst.burst_id.clone(),
            completed_steps,
            aborted: None,
        }
    }
}
