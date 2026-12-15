//! Client-side fail-closed action authorization, domain/vault redaction rules,
//! and synthetic vs. physical input takeover tracking.

use fd_protocol::actions::{
    ActionStep, MAX_DRAG_WAYPOINTS, MAX_TYPED_TEXT_CHARS, MAX_WAIT_DURATION_MS, ShortcutKey,
};
use fd_protocol::driver::{DriverError, OsDriver};
use fd_protocol::geometry::LogicalPoint;
use fd_protocol::safety::{
    HitTargetSnapshot, MaskRect, RiskTier, SafetyVerdict, WindowProcessSnapshot, WindowScope,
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
/// The host must filter to approved content, paint opaque masks over protected
/// regions and drop stale frames. A window snapshot cannot establish pixel safety.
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
    const CREDENTIAL_NOUNS: &[&str] = &[
        "password", "passcode", "secret", "key", "token", "seed", "cvv",
    ];
    const FINANCIAL_WORDS: &[&str] = &[
        "pay", "payment", "purchase", "buy", "transfer", "wire", "withdraw", "checkout", "order",
        "donate",
    ];
    const YELLOW_SINKS: &[&str] = &[
        "send",
        "submit",
        "delete",
        "remove",
        "erase",
        "trash",
        "wipe",
        "uninstall",
        "format",
        "shutdown",
        "restart",
        "reboot",
        "logout",
        "signout",
        "publish",
        "share",
        "merge",
        "approve",
        "push",
        "deploy",
        "post",
        "export",
        "execute",
        "sudo",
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

    // Never form a credential phrase by joining a label with a different utterance.
    let label = target.label.as_deref().unwrap_or("").to_ascii_lowercase();
    let intent = user_intent.to_ascii_lowercase();
    let words = |c: char| !c.is_ascii_alphanumeric();
    let tokens: Vec<_> = label.split(words).filter(|s| !s.is_empty()).collect();
    let intent_tokens: Vec<_> = intent.split(words).filter(|s| !s.is_empty()).collect();
    let credential_request = |tokens: &[&str]| {
        CREDENTIAL_VERBS.iter().any(|v| tokens.contains(v))
            && tokens.iter().enumerate().any(|(i, n)| {
                CREDENTIAL_NOUNS.contains(n)
                    && !(*n == "key"
                        && matches!(tokens.get(i + 1), Some(&"points" | &"point" | &"metrics"))
                        && !matches!(
                            i.checked_sub(1).and_then(|j| tokens.get(j)),
                            Some(&"api" | &"private" | &"ssh")
                        ))
            })
    };
    let sensitive_label = tokens
        .iter()
        .any(|w| matches!(*w, "password" | "passcode" | "cvv" | "cvc"))
        || tokens.windows(2).any(|pair| {
            matches!(
                pair,
                ["api" | "private" | "ssh", "key"] | ["card", "number"]
            )
        });
    if sensitive_label || credential_request(&tokens) || credential_request(&intent_tokens) {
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
            reason: format!(
                "External/destructive action (`{sink}`) requires physical confirmation"
            ),
        };
    }

    // Intent alone cannot identify the commit step. Keep the fallback for
    // ambiguous controls, without prompting on every editable field.
    if !matches!(target.role.as_deref(), Some("AXTextField" | "AXTextArea"))
        && (tokens.is_empty() || tokens == ["ok"] || !label.is_ascii())
        && FINANCIAL_WORDS
            .iter()
            .chain(YELLOW_SINKS)
            .any(|w| intent_tokens.contains(w))
    {
        return yellow("Ambiguous control during a sensitive task");
    }

    SafetyVerdict {
        tier: RiskTier::Green,
        reason: "Standard UI interaction".to_string(),
    }
}

/// Keep the exact evidence used by the classifier for dispatch and approval.
#[derive(Debug, PartialEq)]
pub struct Assessment {
    pub verdict: SafetyVerdict,
    pub anchor: Option<LogicalPoint>,
    pub targets: Vec<HitTargetSnapshot>,
}

pub fn classify_step(
    driver: &dyn OsDriver,
    step: &ActionStep,
    scope: &WindowScope,
    user_intent: &str,
) -> Result<Assessment, SafetyVerdict> {
    let mut targets = Vec::new();
    let mut resolve = |point: Option<LogicalPoint>| {
        let target = match point {
            Some(p) if !p.is_finite() => return Err(blocked("Non-finite coordinate")),
            Some(p) => driver.hit_test(p),
            None => driver.focused_target(),
        }
        .map_err(driver_err_to_blocked)?;
        if !scope.contains(&target) || target.element_id == 0 {
            return Err(blocked(
                "Unidentified target or outside active window group",
            ));
        }
        let verdict = classify_hit_target(&target, user_intent);
        if verdict.tier == RiskTier::Red {
            return Err(verdict);
        }
        targets.push(target);
        Ok(verdict)
    };

    let (verdict, anchor) = match step {
        ActionStep::Move { to } => {
            resolve(Some(*to))?;
            (green("Validated pointer move"), Some(*to))
        }
        ActionStep::Click { at, count, .. } => {
            if !(1..=3).contains(count) {
                return Err(blocked("Invalid click count"));
            }
            (resolve(Some(*at))?, Some(*at))
        }
        ActionStep::Scroll {
            at,
            delta_x,
            delta_y,
        } => {
            if !delta_x.is_finite()
                || !delta_y.is_finite()
                || delta_x.abs() > 10_000.0
                || delta_y.abs() > 10_000.0
            {
                return Err(blocked("Invalid scroll parameters"));
            }
            resolve(Some(*at))?;
            (green("Validated scroll"), Some(*at))
        }
        ActionStep::Drag {
            from,
            to,
            interpolation_steps,
        } => {
            if !(1..=MAX_DRAG_WAYPOINTS).contains(interpolation_steps) {
                return Err(blocked("Invalid drag waypoint count"));
            }
            // Resolve both endpoints first. A cross-window prompt must never override Red.
            let mut verdict = resolve(Some(*from))?.max_severity(resolve(Some(*to))?);
            if targets[0].window_id != targets[1].window_id {
                verdict = verdict.max_severity(yellow("Cross-window drag"));
            }
            (verdict, Some(*to))
        }
        ActionStep::TypeText { text } => {
            if text.is_empty() || text.chars().count() > MAX_TYPED_TEXT_CHARS {
                return Err(blocked("Typed text empty or exceeds maximum length"));
            }
            if text
                .chars()
                .any(|c| c.is_control() || matches!(c, '\u{2028}' | '\u{2029}'))
            {
                return Err(blocked(
                    "Control characters require explicit Shortcut steps",
                ));
            }
            let verdict = resolve(None)?;
            if !matches!(
                targets[0].role.as_deref(),
                Some("AXTextField" | "AXTextArea" | "AXSearchField")
            ) {
                return Err(blocked("Typing requires a recognized text input"));
            }
            (verdict, None)
        }
        ActionStep::Shortcut { modifiers, key } => {
            let mut verdict = resolve(None)?;
            if !modifiers.is_empty()
                || !matches!(
                    key,
                    ShortcutKey::ArrowUp
                        | ShortcutKey::ArrowDown
                        | ShortcutKey::ArrowLeft
                        | ShortcutKey::ArrowRight
                )
            {
                verdict = verdict.max_severity(yellow("Shortcut requires physical confirmation"));
            }
            (verdict, None)
        }
        ActionStep::Wait { duration_ms } => {
            if *duration_ms > MAX_WAIT_DURATION_MS {
                return Err(blocked("Wait exceeds MAX_WAIT_DURATION_MS"));
            }
            (green("Bounded wait"), None)
        }
    };
    Ok(Assessment {
        verdict,
        anchor,
        targets,
    })
}

fn yellow(reason: &str) -> SafetyVerdict {
    SafetyVerdict {
        tier: RiskTier::Yellow,
        reason: reason.into(),
    }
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
            element_id: 1,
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

        let field = HitTargetSnapshot {
            label: Some("Body".into()),
            role: Some("AXTextArea".into()),
            ..send_btn.clone()
        };
        assert_eq!(
            classify_hit_target(&field, "send the email").tier,
            RiskTier::Green
        );
        assert_eq!(
            classify_hit_target(&field, "copy the key points").tier,
            RiskTier::Green
        );
        assert_eq!(
            classify_hit_target(&field, "copy the API key").tier,
            RiskTier::Red
        );
        let ambiguous = HitTargetSnapshot {
            label: Some("OK".into()),
            ..send_btn.clone()
        };
        assert_eq!(
            classify_hit_target(&ambiguous, "delete the file").tier,
            RiskTier::Yellow
        );

        let key = HitTargetSnapshot {
            label: Some("API key".into()),
            ..field
        };
        assert_eq!(classify_hit_target(&key, "copy").tier, RiskTier::Red);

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
