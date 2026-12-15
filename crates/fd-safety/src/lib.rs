//! Client-side fail-closed action authorization, domain/vault redaction rules,
//! and synthetic vs. physical input takeover tracking.

pub mod intent;

use fd_protocol::actions::{
    ActionStep, MAX_DRAG_WAYPOINTS, MAX_TYPED_TEXT_CHARS, MAX_WAIT_DURATION_MS,
};
use fd_protocol::driver::{DriverError, OsDriver};
use fd_protocol::geometry::LogicalPoint;
use fd_protocol::safety::{
    ActionEffect, HitTargetSnapshot, MaskRect, RiskTier, SafetyVerdict, WindowProcessSnapshot,
    WindowScope,
};
use std::collections::VecDeque;

/// Requests cancellation until explicit reset. No live host consumes this ledger yet.
///
/// Only independently trusted physical deltas reliably measure motion across cursor
/// warps. Absolute positions are a fallback estimate. A tag is a suppression hint,
/// never proof of origin, and an absent tag does not establish physical input.
/// Motion within 4 pt and 60 ms of a post can disappear entirely. After a warp
/// the shorter distance from the prior sample or synthetic position can undercount.
/// Delayed untagged echoes outside the filter can cause false aborts.
pub struct SyntheticInputLedger {
    entries: VecDeque<(f64, LogicalPoint)>,
    last_unfiltered_sample: Option<(f64, LogicalPoint)>,
    pending_synthetic_origin: Option<LogicalPoint>,
    estimated_distance_pt: f64,
    last_trusted_sec: Option<f64>,
    trusted_distance_pt: f64,
    takeover_requested: bool,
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
            last_unfiltered_sample: None,
            pending_synthetic_origin: None,
            estimated_distance_pt: 0.0,
            last_trusted_sec: None,
            trusted_distance_pt: 0.0,
            takeover_requested: false,
        }
    }

    /// Check before dispatch, including after recording a malformed post.
    pub fn takeover_requested(&self) -> bool {
        self.takeover_requested
    }

    /// Supply each device displacement once, in logical points, in uptime order.
    /// The caller must independently establish physical origin and exclude warps.
    /// Never derive this stream from tags or differences between cursor positions.
    /// The first displacement counts, including after a gap in physical activity.
    #[must_use]
    pub fn observe_trusted_physical_delta(
        &mut self,
        uptime_sec: f64,
        dx_pt: f64,
        dy_pt: f64,
    ) -> bool {
        if !uptime_sec.is_finite() || !dx_pt.is_finite() || !dy_pt.is_finite() {
            self.takeover_requested = true;
        }
        if self.takeover_requested {
            return true;
        }
        if let Some(prev) = self.last_trusted_sec {
            if uptime_sec < prev {
                self.takeover_requested = true;
                return true;
            }
            if uptime_sec - prev > Self::INACTIVITY_RESET_SEC {
                self.trusted_distance_pt = 0.0;
            }
        }
        self.last_trusted_sec = Some(uptime_sec);
        self.trusted_distance_pt += dx_pt.hypot(dy_pt);
        self.takeover_requested = self.trusted_distance_pt > Self::HUMAN_TAKEOVER_DELTA_PT;
        self.takeover_requested
    }

    pub fn record_synthetic(&mut self, uptime_sec: f64, point: LogicalPoint) {
        if !uptime_sec.is_finite() || !point.is_finite() {
            self.takeover_requested = true;
            return;
        }
        self.evict_old(uptime_sec);
        if self.entries.len() >= Self::MAX_ENTRIES {
            self.entries.pop_front();
        }
        self.entries.push_back((uptime_sec, point));
        self.pending_synthetic_origin = Some(point);
    }

    /// Observes an incoming event-tap mouse movement.
    /// Tagged events and likely echoes do not advance either distance estimate.
    #[must_use]
    pub fn observe_monitor_event(
        &mut self,
        uptime_sec: f64,
        point: LogicalPoint,
        is_tagged_synthetic: bool,
    ) -> bool {
        if !uptime_sec.is_finite() || !point.is_finite() {
            self.takeover_requested = true;
        }
        if self.takeover_requested {
            return true;
        }
        self.evict_old(uptime_sec);
        if is_tagged_synthetic
            || self.entries.iter().any(|(ts, syn_pt)| {
                (uptime_sec - *ts).abs() <= Self::ECHO_WINDOW_SEC
                    && syn_pt.distance_to(point) <= Self::ECHO_RADIUS_PT
            })
        {
            self.pending_synthetic_origin = Some(point);
            return false;
        }

        let synthetic_origin = self.pending_synthetic_origin.take();
        if let Some((prev_ts, prev_pt)) = self.last_unfiltered_sample {
            if uptime_sec - prev_ts > Self::INACTIVITY_RESET_SEC {
                self.estimated_distance_pt = 0.0;
            } else {
                let mut delta = prev_pt.distance_to(point);
                if let Some(origin) = synthetic_origin {
                    delta = delta.min(origin.distance_to(point));
                }
                self.estimated_distance_pt += delta;
            }
        } else {
            self.estimated_distance_pt = 0.0;
        }

        self.last_unfiltered_sample = Some((uptime_sec, point));
        self.takeover_requested = self.estimated_distance_pt > Self::HUMAN_TAKEOVER_DELTA_PT;
        self.takeover_requested
    }

    /// Begin a new burst, retaining recent posts for late echo filtering.
    pub fn reset_takeover(&mut self) {
        self.takeover_requested = false;
        self.last_trusted_sec = None;
        self.trusted_distance_pt = 0.0;
        self.last_unfiltered_sample = None;
        self.pending_synthetic_origin = None;
        self.estimated_distance_pt = 0.0;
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

/// Screen protected content first. A label alone cannot establish a commitment.
fn screen_target(target: &HitTargetSnapshot, user_intent: &str) -> SafetyVerdict {
    const CREDENTIAL_VERBS: &[&str] = &["reveal", "show", "copy", "display", "unhide", "view"];
    const CREDENTIAL_NOUNS: &[&str] = &[
        "password", "passcode", "secret", "key", "token", "seed", "cvv",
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

    green("Target passed protected-content checks")
}

/// Keep the exact evidence used by the classifier for dispatch and approval.
#[derive(Debug, PartialEq)]
pub struct Assessment {
    pub verdict: SafetyVerdict,
    pub effect: ActionEffect,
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
        let verdict = screen_target(&target, user_intent);
        if verdict.tier == RiskTier::Red {
            return Err(verdict);
        }
        targets.push(target);
        Ok(())
    };

    let anchor = match step {
        ActionStep::Move { to } => {
            resolve(Some(*to))?;
            Some(*to)
        }
        ActionStep::Click { at, count, .. } => {
            if !(1..=3).contains(count) {
                return Err(blocked("Invalid click count"));
            }
            resolve(Some(*at))?;
            Some(*at)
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
            Some(*at)
        }
        ActionStep::Drag {
            from,
            to,
            interpolation_steps,
        } => {
            if !(1..=MAX_DRAG_WAYPOINTS).contains(interpolation_steps) {
                return Err(blocked("Invalid drag waypoint count"));
            }
            resolve(Some(*from))?;
            resolve(Some(*to))?;
            Some(*to)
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
            resolve(None)?;
            if !matches!(
                targets[0].role.as_deref(),
                Some("AXTextField" | "AXTextArea" | "AXSearchField")
            ) {
                return Err(blocked("Typing requires a recognized text input"));
            }
            None
        }
        ActionStep::Shortcut { .. } => {
            resolve(None)?;
            None
        }
        ActionStep::Wait { duration_ms } => {
            if *duration_ms > MAX_WAIT_DURATION_MS {
                return Err(blocked("Wait exceeds MAX_WAIT_DURATION_MS"));
            }
            None
        }
    };
    let effect = driver
        .action_effect(step, &targets)
        .map_err(driver_err_to_blocked)?;
    let verdict = match &effect {
        ActionEffect::Reversible => green("Reversible step"),
        ActionEffect::Commit { summary, revision }
            if !summary.trim().is_empty() && *revision != 0 =>
        {
            if matches!(step, ActionStep::Click { count, .. } if *count != 1) {
                return Err(blocked("A single approval covers one click only"));
            }
            yellow("Final action requires physical approval")
        }
        _ => return Err(blocked("Cannot establish the effect of this step")),
    };
    Ok(Assessment {
        verdict,
        effect,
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

    // Warps replace the cursor. Delayed callbacks report historical coordinates
    // without moving it again. The device contributes 2 pt per 4 ms throughout.
    fn replay_warps(
        period_ms: u32,
        moving: bool,
        delay_ms: u32,
        tagged: bool,
        trusted: bool,
    ) -> Option<u32> {
        let mut ledger = SyntheticInputLedger::new();
        let target = |ms| LogicalPoint::new(500.0 + if moving { f64::from(ms) } else { 0.0 }, 0.0);
        let mut cursor = target(0);
        // Start posts before the device moves so even 81 ms echoes arrive
        // during the first 40 ms of physical motion.
        const START_MS: u32 = 120;
        for ms in 0..=START_MS + 800 {
            let t = f64::from(ms) / 1000.0;
            if ms > START_MS && ms.is_multiple_of(4) {
                cursor.x += 2.0;
                let stop = if trusted {
                    ledger.observe_trusted_physical_delta(t, 2.0, 0.0)
                } else {
                    ledger.observe_monitor_event(t, cursor, false)
                };
                if stop {
                    return Some(ms - START_MS);
                }
            }
            if ms.is_multiple_of(period_ms) {
                cursor = target(ms);
                ledger.record_synthetic(t, cursor);
            }
            if ms >= delay_ms && (ms - delay_ms).is_multiple_of(period_ms) {
                assert!(!ledger.observe_monitor_event(t, target(ms - delay_ms), tagged));
            }
        }
        None
    }

    #[test]
    fn takeover_during_cursor_warps() {
        // Repeated absolute offsets alone cannot establish physical origin.
        assert_eq!(replay_warps(12, false, 0, true, false), None);
        for period in [12, 8, 4] {
            for moving in [false, true] {
                for (delay, tagged) in [(0, true), (17, true), (17, false), (81, true)] {
                    assert_eq!(
                        replay_warps(period, moving, delay, tagged, true),
                        Some(40),
                        "period={period} moving={moving} delay={delay} tagged={tagged}"
                    );
                }
            }
        }
    }

    #[test]
    fn trusted_distance_is_independent_and_takeover_latches_until_reset() {
        let mut ledger = SyntheticInputLedger::new();
        let p = LogicalPoint::new(500.0, 0.0);
        assert!(!ledger.observe_trusted_physical_delta(0.0, 18.0, 0.0));
        assert!(!ledger.observe_monitor_event(0.2, p, false));
        assert!(!ledger.observe_trusted_physical_delta(0.3, 0.0, -18.0));
        ledger.record_synthetic(0.31, p);
        assert!(!ledger.observe_monitor_event(0.32, p, true));
        assert!(ledger.observe_trusted_physical_delta(0.33, 0.0, 1.0));
        ledger.record_synthetic(1.0, p);
        assert!(ledger.observe_monitor_event(1.0, p, true));
        assert!(ledger.observe_trusted_physical_delta(2.0, 0.0, 0.0));
        assert!(ledger.takeover_requested());
        ledger.reset_takeover();
        assert!(!ledger.takeover_requested());
        assert!(!ledger.observe_trusted_physical_delta(2.01, 0.0, 1.0));
        assert!(ledger.observe_trusted_physical_delta(3.0, 12.0, 16.0));
    }

    #[test]
    fn trusted_time_regression_stops_dispatch() {
        let mut ledger = SyntheticInputLedger::new();
        assert!(!ledger.observe_trusted_physical_delta(1.0, 1.0, 0.0));
        assert!(ledger.observe_trusted_physical_delta(0.9, 1.0, 0.0));
        assert!(ledger.takeover_requested());
    }

    #[test]
    fn nonfinite_input_requests_takeover_even_for_echoes() {
        for bad in [f64::NAN, f64::INFINITY, f64::NEG_INFINITY] {
            for (t, x, y) in [(bad, 0.0, 0.0), (0.0, bad, 0.0), (0.0, 0.0, bad)] {
                let mut ledger = SyntheticInputLedger::new();
                assert!(ledger.observe_trusted_physical_delta(t, x, y));
                assert!(ledger.observe_trusted_physical_delta(1.0, 0.0, 0.0));
                ledger.reset_takeover();
                assert!(ledger.observe_monitor_event(t, LogicalPoint::new(x, y), true));
                ledger.reset_takeover();
                ledger.record_synthetic(t, LogicalPoint::new(x, y));
                assert!(ledger.takeover_requested());
            }
        }
    }

    #[test]
    fn takeover_at_500_pt_per_second_survives_interleaved_posts() {
        for cadence in [None, Some(3), Some(1)] {
            let mut ledger = SyntheticInputLedger::new();
            let first_trip = (0..200).find(|&i| {
                let t = f64::from(i + 1) * 0.004;
                let x = f64::from(i + 1) * 2.0;
                if cadence.is_some_and(|n| i % n == 0) {
                    ledger.record_synthetic(t, LogicalPoint::new(1000.0 + x, 500.0));
                }
                ledger.observe_monitor_event(t, LogicalPoint::new(x, 500.0), false)
            });
            // Index 9 is exactly 18 pt. Index 10 is the first sample over it.
            assert_eq!(first_trip, Some(10), "post cadence {cadence:?}");
        }
    }

    #[test]
    fn takeover_counts_only_residual_motion_across_cursor_jumps() {
        let mut ledger = SyntheticInputLedger::new();
        let point = |x| LogicalPoint::new(x, 0.0);
        assert!(!ledger.observe_monitor_event(0.0, point(0.0), false));
        for i in 1..=4 {
            let t = f64::from(i) * 0.020;
            let x = f64::from(i) * 500.0;
            ledger.record_synthetic(t, point(x));
            assert!(!ledger.observe_monitor_event(t + 0.001, point(x), true));
            assert!(!ledger.observe_monitor_event(t + 0.002, point(x), false));
            // Five observable points after each jump, outside the echo radius.
            assert_eq!(
                ledger.observe_monitor_event(t + 0.004, point(x + 5.0), false),
                i == 4
            );
        }
    }

    #[test]
    fn takeover_uses_a_synthetic_origin_for_only_the_next_physical_delta() {
        for tagged_only in [false, true] {
            let mut ledger = SyntheticInputLedger::new();
            let point = |x| LogicalPoint::new(x, 0.0);
            assert!(!ledger.observe_monitor_event(0.0, point(0.0), false));
            if tagged_only {
                assert!(!ledger.observe_monitor_event(0.01, point(500.0), true));
            } else {
                ledger.record_synthetic(0.01, point(500.0));
            }
            // A 10 pt nudge followed by a reversal after the echo window.
            assert!(!ledger.observe_monitor_event(0.02, point(510.0), false));
            assert!(ledger.observe_monitor_event(0.08, point(500.0), false));
        }
    }

    #[test]
    fn takeover_filters_synthetic_motion_without_extending_physical_activity() {
        let mut ledger = SyntheticInputLedger::new();
        let point = |x| LogicalPoint::new(x, 0.0);
        assert!(!ledger.observe_monitor_event(0.0, point(0.0), false));
        assert!(!ledger.observe_monitor_event(0.01, point(18.0), false));
        for i in 1..=30 {
            let t = f64::from(i) * 0.010;
            let p = point(f64::from(i) * 100.0);
            ledger.record_synthetic(t, p);
            assert!(!ledger.observe_monitor_event(t, p, true));
            assert!(!ledger.observe_monitor_event(t, p, false));
        }
        assert!(!ledger.observe_monitor_event(0.31, point(40.0), false));
        assert!(!ledger.observe_monitor_event(0.32, point(58.0), false));
        ledger.record_synthetic(0.33, point(500.0));
        ledger.reset_takeover();
        assert!(!ledger.observe_monitor_event(0.34, point(500.0), false));
        assert!(!ledger.observe_monitor_event(0.35, point(60.0), false));
        assert!(ledger.observe_monitor_event(0.36, point(79.0), false));
    }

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
    fn protected_content_is_blocked_before_effect_resolution() {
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
        let field = HitTargetSnapshot {
            label: Some("Body".into()),
            role: Some("AXTextArea".into()),
            ..send_btn.clone()
        };
        assert_eq!(
            screen_target(&field, "send the email").tier,
            RiskTier::Green
        );
        assert_eq!(
            screen_target(&field, "copy the key points").tier,
            RiskTier::Green
        );
        assert_eq!(
            screen_target(&field, "copy the API key").tier,
            RiskTier::Red
        );
        let key = HitTargetSnapshot {
            label: Some("API key".into()),
            ..field
        };
        assert_eq!(screen_target(&key, "copy").tier, RiskTier::Red);

        let password_input = HitTargetSnapshot {
            is_secure_text_field: true,
            label: Some("Field".into()),
            ..send_btn
        };
        assert_eq!(
            screen_target(&password_input, "type text").tier,
            RiskTier::Red
        );
    }
}
