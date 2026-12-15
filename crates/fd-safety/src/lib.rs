//! Client-side fail-closed action authorization, domain/vault redaction rules,
//! and synthetic vs. physical input takeover tracking.

use fd_protocol::actions::{
    ActionStep, KeyModifier, MAX_DRAG_WAYPOINTS, MAX_TYPED_TEXT_CHARS, MAX_WAIT_DURATION_MS,
};
use fd_protocol::driver::{DriverError, OsDriver};
use fd_protocol::geometry::LogicalPoint;
use fd_protocol::safety::{
    HitTargetSnapshot, MaskRect, RiskTier, SafetyVerdict, WindowProcessSnapshot,
};
use std::collections::VecDeque;

/// Tracks physical human mouse takeover while filtering synthetic events.
///
/// Primary identification uses explicit per-process event tagging (`is_tagged_synthetic`,
/// e.g. `CGEventField.eventSourceUserData` on macOS, pending live tap propagation check).
/// Human takeover distance resets after `INACTIVITY_RESET_SEC` (`250 ms`) and at burst boundaries
/// so isolated micro-movements separated in time never accumulate into a false abort.
pub struct SyntheticInputLedger {
    entries: VecDeque<(f64, LogicalPoint)>,
    last_physical_sample: Option<(f64, LogicalPoint)>,
    cumulative_human_delta_pt: f64,
}

impl Default for SyntheticInputLedger {
    fn default() -> Self {
        Self::new()
    }
}

impl SyntheticInputLedger {
    pub const MAX_ENTRIES: usize = 256;
    pub const ECHO_WINDOW_SEC: f64 = 0.060;
    pub const ECHO_RADIUS_PT: f64 = 4.0;
    pub const RETENTION_SEC: f64 = 1.0;
    pub const INACTIVITY_RESET_SEC: f64 = 0.250;
    pub const HUMAN_TAKEOVER_DELTA_PT: f64 = 18.0;

    pub fn new() -> Self {
        Self {
            entries: VecDeque::with_capacity(Self::MAX_ENTRIES),
            last_physical_sample: None,
            cumulative_human_delta_pt: 0.0,
        }
    }

    pub fn record_synthetic(&mut self, uptime_sec: f64, point: LogicalPoint) {
        self.evict_old(uptime_sec);
        if self.entries.len() >= Self::MAX_ENTRIES {
            self.entries.pop_front();
        }
        self.entries.push_back((uptime_sec, point));
        // Reset physical anchor so subsequent external delta is measured from post-synthetic human motion,
        // never counting the synthetic cursor jump itself.
        self.last_physical_sample = None;
    }

    /// Observes an incoming event-tap mouse movement.
    /// If `is_tagged_synthetic` is true (verified `eventSourceUserData` tag), it is ignored in O(1).
    pub fn observe_monitor_event(
        &mut self,
        uptime_sec: f64,
        point: LogicalPoint,
        is_tagged_synthetic: bool,
    ) -> bool {
        self.evict_old(uptime_sec);
        if is_tagged_synthetic {
            return false;
        }

        let matches_untagged_echo = self.entries.iter().any(|(ts, syn_pt)| {
            (uptime_sec - *ts).abs() <= Self::ECHO_WINDOW_SEC
                && syn_pt.distance_to(point) <= Self::ECHO_RADIUS_PT
        });
        if matches_untagged_echo {
            return false;
        }

        if let Some((prev_ts, prev_pt)) = self.last_physical_sample {
            if uptime_sec - prev_ts > Self::INACTIVITY_RESET_SEC {
                self.cumulative_human_delta_pt = 0.0;
            } else {
                self.cumulative_human_delta_pt += prev_pt.distance_to(point);
            }
        } else {
            self.cumulative_human_delta_pt = 0.0;
        }

        self.last_physical_sample = Some((uptime_sec, point));
        self.cumulative_human_delta_pt > Self::HUMAN_TAKEOVER_DELTA_PT
    }

    pub fn reset_takeover(&mut self) {
        self.last_physical_sample = None;
        self.cumulative_human_delta_pt = 0.0;
    }

    fn evict_old(&mut self, now_sec: f64) {
        while let Some((ts, _)) = self.entries.front() {
            if now_sec - *ts > Self::RETENTION_SEC {
                self.entries.pop_front();
            } else {
                break;
            }
        }
    }
}

pub fn is_protected_app(bundle_id: Option<&str>, executable_name: Option<&str>) -> bool {
    const PROTECTED_BUNDLE_PREFIXES: &[&str] = &[
        "com.1password.",
        "com.agilebits.onepassword",
        "com.bitwarden.",
        "com.apple.keychainaccess",
        "com.apple.securityagent",
        "com.apple.passkitui",
        "com.apple.notificationcenterui",
    ];
    const PROTECTED_WIN_EXECUTABLES: &[&str] = &[
        "1password.exe",
        "bitwarden.exe",
        "keepass.exe",
        "keepassxc.exe",
        "credentialuibroker.exe",
        "consent.exe",
    ];
    if let Some(b) = bundle_id {
        let lower = b.trim().to_ascii_lowercase();
        if PROTECTED_BUNDLE_PREFIXES
            .iter()
            .any(|p| lower.starts_with(p))
        {
            return true;
        }
    }
    if let Some(exe) = executable_name {
        let lower = exe.trim().to_ascii_lowercase();
        if PROTECTED_WIN_EXECUTABLES.contains(&lower.as_str()) {
            return true;
        }
    }
    false
}

/// Strict domain matcher: matches `.bank` TLD or exact domain / dot-delimited subdomain.
/// `notpaypal.com` does NOT match `paypal.com`.
pub fn is_sensitive_hostname(raw_host: &str) -> bool {
    const SENSITIVE_DOMAINS: &[&str] = &[
        "1password.com",
        "bitwarden.com",
        "chase.com",
        "bankofamerica.com",
        "stripe.com",
        "paypal.com",
        "mercury.com",
        "okta.com",
        "auth0.com",
    ];
    let host = raw_host.trim().trim_end_matches('.').to_ascii_lowercase();
    if host.is_empty() {
        return false;
    }
    if host.ends_with(".bank") {
        return true;
    }
    SENSITIVE_DOMAINS.iter().any(|domain| {
        host == *domain
            || (host.len() > domain.len()
                && host.ends_with(domain)
                && host.as_bytes()[host.len() - domain.len() - 1] == b'.')
    })
}

/// Computes opaque pixel-buffer blackout rectangles for third-party protected windows.
///
/// Defense-in-depth with `SCContentFilter`:
/// 1. Known vault/auth applications (`1Password`, `Bitwarden`, `Keychain`, `SecurityAgent`,
///    `PassKitUI`, `NotificationCenterUI`) are ALSO excluded at the `SCContentFilter` application
///    level in `WindowServer` so opening or dragging a vault never leaks for a single TOCTOU frame.
/// 2. Painting an opaque blackout mask over known protected `win.bounds` ensures occluded windows
///    behind a vault are not exposed to the model and prevents clicking through an excluded vault.
pub fn compute_opaque_redaction_masks(windows: &[WindowProcessSnapshot]) -> Vec<MaskRect> {
    let mut masks = Vec::new();
    for win in windows {
        if is_protected_app(win.bundle_id.as_deref(), win.executable_name.as_deref()) {
            masks.push(MaskRect {
                bounds: win.bounds,
                reason: format!("protected_app:{}", win.app_name),
            });
            continue;
        }
        if let Some(host) = &win.active_browser_host
            && is_sensitive_hostname(host)
        {
            masks.push(MaskRect {
                bounds: win.bounds,
                reason: format!("sensitive_host:{host}"),
            });
            continue;
        }
        if let Some(title) = &win.window_title {
            let t = title.to_ascii_lowercase();
            if t.contains(".env") || t.contains("id_rsa") || t.contains("id_ed25519") {
                masks.push(MaskRect {
                    bounds: win.bounds,
                    reason: "secret_file_window".to_string(),
                });
            }
        }
    }
    masks
}

/// Classifies a resolved UI target against user intent.
pub fn classify_hit_target(target: &HitTargetSnapshot, user_intent: &str) -> SafetyVerdict {
    const CREDENTIAL_VERBS: &[&str] = &["reveal", "show", "copy", "display", "unhide", "view"];
    const CREDENTIAL_NOUNS: &[&str] = &["password", "passcode", "secret", "key", "token", "seed", "cvv"];
    const FINANCIAL_WORDS: &[&str] = &[
        "pay", "payment", "purchase", "buy", "transfer", "wire", "withdraw", "checkout", "order",
        "donate",
    ];
    const YELLOW_SINKS: &[&str] = &[
        "send", "submit", "delete", "remove", "erase", "trash", "wipe", "uninstall", "format",
        "shutdown", "restart", "reboot", "logout", "signout", "publish", "share", "merge",
        "approve", "push", "deploy", "post", "export", "execute", "sudo",
    ];

    if target.is_secure_text_field
        || target
            .role
            .as_deref()
            .is_some_and(|r| r.eq_ignore_ascii_case("AXSecureTextField"))
    {
        return SafetyVerdict {
            tier: RiskTier::Red,
            reason: "Secure credential/CVV input field is blocked".to_string(),
        };
    }

    if is_protected_app(
        target.bundle_id.as_deref(),
        target.executable_name.as_deref(),
    ) {
        return SafetyVerdict {
            tier: RiskTier::Red,
            reason: "Protected credential/OS security process".to_string(),
        };
    }

    let combined = format!(
        "{} {}",
        target.label.as_deref().unwrap_or(""),
        user_intent
    )
    .to_ascii_lowercase();

    let tokens: Vec<&str> = combined
        .split(|c: char| !c.is_ascii_alphanumeric())
        .filter(|s| !s.is_empty())
        .collect();

    if CREDENTIAL_VERBS.iter().any(|v| tokens.contains(v))
        && CREDENTIAL_NOUNS.iter().any(|n| tokens.contains(n))
    {
        return SafetyVerdict {
            tier: RiskTier::Red,
            reason: "Credential reveal/exfiltration blocked".to_string(),
        };
    }

    if target.is_terminal_host {
        return SafetyVerdict {
            tier: RiskTier::Yellow,
            reason: "Terminal/shell host interaction requires physical confirmation".to_string(),
        };
    }

    if let Some(fin) = FINANCIAL_WORDS.iter().find(|w| tokens.contains(w)) {
        return SafetyVerdict {
            tier: RiskTier::Yellow,
            reason: format!("Financial action (`{fin}`) requires physical confirmation"),
        };
    }

    if let Some(sink) = YELLOW_SINKS.iter().find(|w| tokens.contains(w)) {
        return SafetyVerdict {
            tier: RiskTier::Yellow,
            reason: format!("External/destructive action (`{sink}`) requires physical confirmation"),
        };
    }

    SafetyVerdict {
        tier: RiskTier::Green,
        reason: "Standard UI interaction".to_string(),
    }
}

/// Exhaustive, fail-closed step authorization across ALL `ActionStep` variants.
///
/// - Failed `hit_test` or `focused_target` resolution NEVER falls through to injection (`RiskTier::Red`).
/// - Shortcuts (`Cmd+Enter`, `Return`, `Delete`, `Cmd+V`, etc.), typed newlines/control chars,
///   and multi-endpoint drags are classified alongside clicks.
pub fn classify_step(
    driver: &dyn OsDriver,
    step: &ActionStep,
    expected_window_id: u64,
    user_intent: &str,
) -> (SafetyVerdict, Option<LogicalPoint>) {
    match step {
        ActionStep::Move { to } => {
            if !to.is_finite() {
                return (blocked("Non-finite move coordinate"), None);
            }
            let target = match resolve_point_checked(driver, *to, expected_window_id) {
                Ok(t) => t,
                Err(verdict) => return (verdict, Some(*to)),
            };
            let v = classify_hit_target(&target, user_intent);
            // Moving over a Yellow button is safe, but moving into a Red security agent is blocked.
            if v.tier == RiskTier::Red {
                (v, Some(*to))
            } else {
                (green("Validated pointer move"), Some(*to))
            }
        }
        ActionStep::Click { at, count, .. } => {
            if !at.is_finite() || *count == 0 || *count > 3 {
                return (blocked("Invalid click geometry or count"), None);
            }
            match resolve_point_checked(driver, *at, expected_window_id) {
                Ok(target) => (classify_hit_target(&target, user_intent), Some(*at)),
                Err(verdict) => (verdict, Some(*at)),
            }
        }
        ActionStep::Scroll {
            at,
            delta_x,
            delta_y,
        } => {
            if !at.is_finite()
                || !delta_x.is_finite()
                || !delta_y.is_finite()
                || delta_x.abs() > 10_000.0
                || delta_y.abs() > 10_000.0
            {
                return (blocked("Invalid scroll parameters"), None);
            }
            match resolve_point_checked(driver, *at, expected_window_id) {
                Ok(target) => {
                    let v = classify_hit_target(&target, user_intent);
                    if v.tier == RiskTier::Red {
                        (v, Some(*at))
                    } else {
                        (green("Validated scroll"), Some(*at))
                    }
                }
                Err(verdict) => (verdict, Some(*at)),
            }
        }
        ActionStep::Drag {
            from,
            to,
            interpolation_steps,
        } => {
            if !from.is_finite()
                || !to.is_finite()
                || *interpolation_steps == 0
                || *interpolation_steps > MAX_DRAG_WAYPOINTS
            {
                return (blocked("Invalid drag endpoints or waypoint count"), None);
            }
            let src = match resolve_point_checked(driver, *from, expected_window_id) {
                Ok(t) => t,
                Err(verdict) => return (verdict, Some(*from)),
            };
            let dst = match resolve_point_checked(driver, *to, expected_window_id) {
                Ok(t) => t,
                Err(verdict) => return (verdict, Some(*to)),
            };
            if src.window_id != dst.window_id {
                return (
                    SafetyVerdict {
                        tier: RiskTier::Yellow,
                        reason: "Cross-window drag requires physical confirmation".to_string(),
                    },
                    Some(*to),
                );
            }
            let combined =
                classify_hit_target(&src, user_intent).max_severity(classify_hit_target(&dst, user_intent));
            (combined, Some(*to))
        }
        ActionStep::TypeText { text } => {
            if text.is_empty() || text.chars().count() > MAX_TYPED_TEXT_CHARS {
                return (blocked("Typed text empty or exceeds maximum length"), None);
            }
            let focused = match resolve_focus_checked(driver, expected_window_id) {
                Ok(t) => t,
                Err(verdict) => return (verdict, None),
            };
            let mut verdict = classify_hit_target(&focused, user_intent);
            if text.contains('\n') || text.contains('\r') {
                verdict = verdict.max_severity(SafetyVerdict {
                    tier: RiskTier::Yellow,
                    reason: "Typed newline/submit character requires physical confirmation"
                        .to_string(),
                });
            }
            (verdict, None)
        }
        ActionStep::Shortcut { modifiers, key } => {
            let k = key.trim().to_ascii_lowercase();
            if k.is_empty() {
                return (blocked("Empty shortcut key"), None);
            }
            let focused = match resolve_focus_checked(driver, expected_window_id) {
                Ok(t) => t,
                Err(verdict) => return (verdict, None),
            };
            let mut verdict = classify_hit_target(&focused, user_intent);

            let has_cmd_or_ctrl = modifiers
                .iter()
                .any(|m| matches!(m, KeyModifier::Cmd | KeyModifier::Ctrl));
            let is_submit_or_destructive_key = matches!(
                k.as_str(),
                "return" | "enter" | "kp_enter" | "delete" | "forwarddelete"
            ) || (has_cmd_or_ctrl
                && matches!(k.as_str(), "r" | "q" | "w" | "v" | "backspace" | "d"));

            if (has_cmd_or_ctrl && matches!(k.as_str(), "return" | "enter"))
                || is_submit_or_destructive_key
            {
                verdict = verdict.max_severity(SafetyVerdict {
                    tier: RiskTier::Yellow,
                    reason: format!(
                        "Commit/destructive shortcut (`{modifiers:?}+{k}`) requires physical confirmation"
                    ),
                });
            }
            (verdict, None)
        }
        ActionStep::Wait { duration_ms } => {
            if *duration_ms > MAX_WAIT_DURATION_MS {
                (blocked("Wait exceeds MAX_WAIT_DURATION_MS"), None)
            } else {
                (green("Bounded wait"), None)
            }
        }
    }
}

fn resolve_point_checked(
    driver: &dyn OsDriver,
    point: LogicalPoint,
    expected_window_id: u64,
) -> Result<HitTargetSnapshot, SafetyVerdict> {
    let snapshot = driver.hit_test(point).map_err(driver_err_to_blocked)?;
    if snapshot.window_id != expected_window_id {
        return Err(SafetyVerdict {
            tier: RiskTier::Red,
            reason: format!(
                "Target window {} does not match authorized window {expected_window_id}",
                snapshot.window_id
            ),
        });
    }
    Ok(snapshot)
}

fn resolve_focus_checked(
    driver: &dyn OsDriver,
    expected_window_id: u64,
) -> Result<HitTargetSnapshot, SafetyVerdict> {
    let snapshot = driver.focused_target().map_err(driver_err_to_blocked)?;
    if snapshot.window_id != expected_window_id {
        return Err(SafetyVerdict {
            tier: RiskTier::Red,
            reason: format!(
                "Focused window {} does not match authorized window {expected_window_id}",
                snapshot.window_id
            ),
        });
    }
    Ok(snapshot)
}

fn driver_err_to_blocked(err: DriverError) -> SafetyVerdict {
    SafetyVerdict {
        tier: RiskTier::Red,
        reason: format!("Fail-closed target lookup failure: {err}"),
    }
}

fn blocked(reason: &str) -> SafetyVerdict {
    SafetyVerdict {
        tier: RiskTier::Red,
        reason: reason.to_string(),
    }
}

fn green(reason: &str) -> SafetyVerdict {
    SafetyVerdict {
        tier: RiskTier::Green,
        reason: reason.to_string(),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn tagged_synthetic_event_and_inactivity_decay_prevent_false_abort() {
        let mut ledger = SyntheticInputLedger::new();
        ledger.record_synthetic(10.000, LogicalPoint::new(400.0, 300.0));
        // Tagged synthetic event ignored regardless of coordinates.
        assert!(!ledger.observe_monitor_event(10.005, LogicalPoint::new(400.0, 300.0), true));

        // Tiny 10pt human nudges separated by 1.5s do NOT accumulate across inactivity gaps.
        assert!(!ledger.observe_monitor_event(11.000, LogicalPoint::new(500.0, 300.0), false));
        assert!(!ledger.observe_monitor_event(11.050, LogicalPoint::new(510.0, 300.0), false));
        assert!(!ledger.observe_monitor_event(12.600, LogicalPoint::new(520.0, 300.0), false));

        // Continuous >18pt human sweep within 250ms trips takeover immediately.
        assert!(ledger.observe_monitor_event(12.620, LogicalPoint::new(545.0, 300.0), false));
    }

    #[test]
    fn hostname_matcher_rejects_lookalike_suffixes() {
        assert!(is_sensitive_hostname("paypal.com"));
        assert!(is_sensitive_hostname("dashboard.stripe.com"));
        assert!(is_sensitive_hostname("firstrepublic.bank"));
        assert!(!is_sensitive_hostname("notpaypal.com"));
        assert!(!is_sensitive_hostname("example.com"));
    }

    #[test]
    fn gmail_send_and_secure_fields_classify_properly() {
        let send_btn = HitTargetSnapshot {
            window_id: 7,
            owner_pid: 412,
            bundle_id: Some("com.google.Chrome".into()),
            executable_name: Some("Google Chrome".into()),
            role: Some("AXButton".into()),
            label: Some("Send (Cmd+Enter)".into()),
            is_secure_text_field: false,
            is_terminal_host: false,
        };
        assert_eq!(
            classify_hit_target(&send_btn, "finish email").tier,
            RiskTier::Yellow
        );

        let password_input = HitTargetSnapshot {
            is_secure_text_field: true,
            label: Some("Field".into()),
            ..send_btn
        };
        assert_eq!(
            classify_hit_target(&password_input, "type text").tier,
            RiskTier::Red
        );
    }
}
