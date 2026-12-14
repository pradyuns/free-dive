//! Client-side 3-layer safety enclave + synthetic vs. physical HID ledger.

use fd_protocol::geometry::LogicalPoint;
use fd_protocol::safety::{
    HitTargetSnapshot, MaskRect, RiskTier, SafetyVerdict, WindowProcessSnapshot,
};
use std::collections::VecDeque;

/// Echo-suppression ledger for macOS `CGEvent.post(tap: .cghidEventTap)`.
///
/// Synthetic mouse events posted to HID echo back into global `NSEvent`/`CGEventTap` monitors.
/// Matches events within `<= 60 ms` and `<= 4.0 pt` of a posted synthetic coordinate;
/// any non-synthetic movement accumulating `> 18.0 pt` trips the `<2 ms` physical kill switch.
pub struct SyntheticInputLedger {
    entries: VecDeque<(f64, LogicalPoint)>,
    last_physical_point: Option<LogicalPoint>,
    cumulative_human_delta_pt: f64,
}

impl Default for SyntheticInputLedger {
    fn default() -> Self {
        Self::new()
    }
}

impl SyntheticInputLedger {
    pub const ECHO_WINDOW_SEC: f64 = 0.060;
    pub const ECHO_RADIUS_PT: f64 = 4.0;
    pub const RETENTION_SEC: f64 = 1.0;
    pub const HUMAN_TAKEOVER_DELTA_PT: f64 = 18.0;

    pub fn new() -> Self {
        Self {
            entries: VecDeque::with_capacity(128),
            last_physical_point: None,
            cumulative_human_delta_pt: 0.0,
        }
    }

    pub fn record_synthetic(&mut self, uptime_sec: f64, point: LogicalPoint) {
        self.evict_old(uptime_sec);
        self.entries.push_back((uptime_sec, point));
    }

    /// Returns `true` if a monitored mouse event is a human physical takeover (`> 18 pt`).
    pub fn observe_monitor_event(&mut self, uptime_sec: f64, point: LogicalPoint) -> bool {
        self.evict_old(uptime_sec);
        let is_synthetic_echo = self.entries.iter().any(|(ts, syn_pt)| {
            (uptime_sec - *ts).abs() <= Self::ECHO_WINDOW_SEC
                && syn_pt.distance_to(point) <= Self::ECHO_RADIUS_PT
        });

        if is_synthetic_echo {
            return false;
        }

        if let Some(prev) = self.last_physical_point {
            self.cumulative_human_delta_pt += prev.distance_to(point);
        }
        self.last_physical_point = Some(point);
        self.cumulative_human_delta_pt > Self::HUMAN_TAKEOVER_DELTA_PT
    }

    pub fn reset_takeover(&mut self) {
        self.last_physical_point = None;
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

/// Layer 0 Pre-Capture Pixel Shield: computes blackout rectangles before encoding frames.
pub fn compute_pre_capture_masks(windows: &[WindowProcessSnapshot]) -> Vec<MaskRect> {
    const VAULT_BUNDLES: &[&str] = &[
        "com.1password.1password",
        "com.agilebits.onepassword7",
        "com.bitwarden.desktop",
        "com.apple.keychainaccess",
        "com.apple.SecurityAgent",
    ];
    const SENSITIVE_HOST_SUFFIXES: &[&str] = &[
        ".bank",
        "1password.com",
        "vault.bitwarden.com",
        "chase.com",
        "bankofamerica.com",
        "stripe.com",
        "paypal.com",
        "mercury.com",
        "okta.com",
        "auth0.com",
    ];

    let mut masks = Vec::new();
    for win in windows {
        if let Some(bundle) = &win.bundle_id {
            let lower = bundle.to_ascii_lowercase();
            if VAULT_BUNDLES.iter().any(|b| lower.starts_with(&b.to_ascii_lowercase())) {
                masks.push(MaskRect {
                    bounds: win.bounds,
                    reason: format!("vault_bundle:{bundle}"),
                });
                continue;
            }
        }
        if let Some(host) = &win.active_browser_host {
            let h = host.to_ascii_lowercase();
            if SENSITIVE_HOST_SUFFIXES.iter().any(|s| h == *s || h.ends_with(s)) {
                masks.push(MaskRect {
                    bounds: win.bounds,
                    reason: format!("sensitive_host:{h}"),
                });
                continue;
            }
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

/// Layer 1 `<1 ms` Local Hit-Test Risk Gate.
pub fn classify_hit_target(target: &HitTargetSnapshot, user_intent: &str) -> SafetyVerdict {
    const CREDENTIAL_VERBS: &[&str] = &["reveal", "show", "copy", "display", "unhide", "view"];
    const CREDENTIAL_NOUNS: &[&str] = &["password", "passcode", "secret", "key", "token", "seed"];
    const FINANCIAL_WORDS: &[&str] = &[
        "pay", "payment", "purchase", "buy", "transfer", "wire", "withdraw", "checkout", "order",
        "donate",
    ];
    const YELLOW_SINKS: &[&str] = &[
        "send", "submit", "delete", "remove", "erase", "trash", "wipe", "uninstall", "format",
        "shutdown", "restart", "reboot", "logout", "signout", "publish", "share", "merge",
        "approve", "push", "deploy", "post", "execute", "sudo",
    ];

    if let Some(bundle) = &target.bundle_id {
        let b = bundle.to_ascii_lowercase();
        if b.contains("1password") || b.contains("bitwarden") || b.contains("keychainaccess") || b.contains("securityagent") {
            return SafetyVerdict {
                tier: RiskTier::Red,
                reason: format!("Protected credential/OS security process ({bundle})"),
            };
        }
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
            reason: "Live terminal/TTY shell execution requires confirmation".to_string(),
        };
    }

    if let Some(fin) = FINANCIAL_WORDS.iter().find(|w| tokens.contains(w)) {
        return SafetyVerdict {
            tier: RiskTier::Yellow,
            reason: format!("Financial action (`{fin}`) requires hover confirmation"),
        };
    }

    if let Some(sink) = YELLOW_SINKS.iter().find(|w| tokens.contains(w)) {
        return SafetyVerdict {
            tier: RiskTier::Yellow,
            reason: format!("External/destructive action (`{sink}`) requires hover confirmation"),
        };
    }

    SafetyVerdict {
        tier: RiskTier::Green,
        reason: "Standard UI/canvas interaction".to_string(),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn synthetic_echo_is_ignored_while_human_wiggle_trips_kill_switch() {
        let mut ledger = SyntheticInputLedger::new();
        ledger.record_synthetic(10.000, LogicalPoint::new(400.0, 300.0));
        // Echo arriving 18ms later within 2pt does not trip kill switch.
        assert!(!ledger.observe_monitor_event(10.018, LogicalPoint::new(401.5, 301.0)));

        // Human grabs mouse and wiggles > 18pt outside synthetic trajectory.
        assert!(!ledger.observe_monitor_event(10.200, LogicalPoint::new(500.0, 300.0)));
        assert!(ledger.observe_monitor_event(10.216, LogicalPoint::new(525.0, 300.0)));
    }

    #[test]
    fn gmail_send_triggers_yellow_hover_confirm_pill() {
        let target = HitTargetSnapshot {
            owner_pid: 412,
            bundle_id: Some("com.google.Chrome".into()),
            role: Some("AXButton".into()),
            label: Some("Send (Cmd+Enter)".into()),
            value_preview: None,
            is_terminal_host: false,
        };
        let verdict = classify_hit_target(&target, "finish email");
        assert_eq!(verdict.tier, RiskTier::Yellow);
    }

    #[test]
    fn password_reveal_is_hard_blocked_red() {
        let target = HitTargetSnapshot {
            owner_pid: 500,
            bundle_id: Some("com.google.Chrome".into()),
            role: Some("AXButton".into()),
            label: Some("Reveal secret token".into()),
            value_preview: None,
            is_terminal_host: false,
        };
        let verdict = classify_hit_target(&target, "click button");
        assert_eq!(verdict.tier, RiskTier::Red);
    }
}
