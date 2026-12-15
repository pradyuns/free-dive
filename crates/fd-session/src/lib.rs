//! One interruptible host session. Routes validated model events to the ink canvas
//! or the executor, enforces the host's task scope before any prompt or dispatch,
//! and drops pending work and queued context on cancellation or a privacy change.
//!
//! Host obligations:
//! - Tag each model event with the `TurnId` of the request that produced it, and
//!   key each burst by the provider's tool-call id.
//! - Call `cancel` on Escape, "stop", pause, yield, speech onset, panel closure or
//!   timeout. Resume in the same window by beginning a new task. Cancellation
//!   cannot retract a frame already handed to the model.
//! - Call `privacy_changed` with a larger policy generation whenever window, tab or
//!   field sensitivity changes, and stamp frames with it. Frame ids start at 1 and
//!   increase. Verify capture provenance through submission. Packets carry no
//!   window group, so sampling here cannot detect a switch before submission,
//!   a round trip between checks, or navigation inside the same group.
//! - Serialize invalidation with upload and revalidate at native input dispatch.
//!   A scope check cannot retract a frame already handed to the transport.
//! - Only the native panel calls `resolve_confirmation`, after verifying physical
//!   input. Keep the panel above the ink canvas, and fail a present call only when
//!   no panel is shown.
//! - Reset the model adapter's own context on a privacy change. `ModelSession` has
//!   no reset, so this session cannot do it. This includes detected scope loss:
//!   reset the adapter, call `privacy_changed` with a newer generation, then
//!   submit and successfully upload a fresh frame before producing model events.
//!   Neither retry nor `cancel` clears this requirement. The host must also
//!   detect away-and-back transitions between reads and invalidate context
//!   across session replacement.

use fd_executor::BurstExecutor;
use fd_models::{ModelSession, ModelSessionError};
use fd_protocol::actions::{AbortReason, ActionStep, BurstExecutionReport};
use fd_protocol::driver::{AppMenuShortcut, CaptureFramePacket, DriverError, OsDriver};
use fd_protocol::geometry::LogicalPoint;
use fd_protocol::models::ModelOutputEvent;
use fd_protocol::overlay::{HostUiCommand, InkCommand};
use fd_protocol::safety::{
    ActionEffect, HitTargetSnapshot, MaskRect, WindowGroup, WindowProcessSnapshot, WindowScope,
};
use std::collections::HashSet;
use std::sync::Mutex;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};

/// Set by the host for each task, never by the model.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum TaskScope {
    DraftOnly,
    MayCommit,
}

/// Issued by `begin_task`. Unique across sessions in this process.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct TurnId {
    session: u64,
    seq: u64,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum SessionError {
    /// From an earlier turn, prompt, frame or policy generation, another session,
    /// or no current task.
    Stale,
    /// This burst id already ran or was refused in this turn.
    DuplicateBurst,
    /// Burst ids are 1 to 64 ASCII letters, digits, `-` or `_`.
    InvalidBurstId,
    /// The turn reached `MAX_BURSTS_PER_TASK` and was ended.
    BurstLimit,
    /// Keyframe recall is not routed by this session yet.
    Unsupported,
    /// Model ink is held back while a native prompt is open.
    PromptOpen,
    /// The canvas refused the ink. The task continues.
    Ink(String),
    /// The executor or host refused.
    Aborted(AbortReason),
}

/// The host driver as the session's executor sees it. Outside a `MayCommit` task,
/// a commitment fails where the executor reads and writes effects, and a prompt
/// fails where it is presented. Records the open prompt's token. After the host
/// fails to dismiss a prompt, refuses new tasks; build a new one to restart.
pub struct ScopedDriver<'a> {
    inner: &'a dyn OsDriver,
    scope: Mutex<Option<TaskScope>>,
    // The session keeps this pinned while the model may retain a frame.
    group: Mutex<Option<WindowGroup>>,
    prompt: Mutex<Option<String>>,
    ui_failed: AtomicBool,
}

impl<'a> ScopedDriver<'a> {
    pub fn new(inner: &'a dyn OsDriver) -> Self {
        Self {
            inner,
            scope: Mutex::new(None),
            group: Mutex::new(None),
            prompt: Mutex::new(None),
            ui_failed: AtomicBool::new(false),
        }
    }

    fn has_open_prompt(&self) -> bool {
        self.prompt.lock().unwrap().is_some()
    }

    fn is_open_prompt(&self, token: &str) -> bool {
        self.prompt.lock().unwrap().as_deref() == Some(token)
    }

    fn set_scope(&self, scope: Option<TaskScope>) {
        *self.scope.lock().unwrap() = scope;
    }

    fn check_commit(&self) -> Result<(), DriverError> {
        if *self.scope.lock().unwrap() != Some(TaskScope::MayCommit) {
            return Err(DriverError::PermissionDenied(
                "this task may not commit".into(),
            ));
        }
        Ok(())
    }

    fn check_effect(&self, effect: &ActionEffect) -> Result<(), DriverError> {
        match effect {
            ActionEffect::Commit { .. } => self.check_commit(),
            _ => Ok(()),
        }
    }
}

impl OsDriver for ScopedDriver<'_> {
    fn capture_frame(
        &self,
        fovea_center: Option<LogicalPoint>,
        opaque_masks: &[MaskRect],
    ) -> Result<CaptureFramePacket, DriverError> {
        self.inner.capture_frame(fovea_center, opaque_masks)
    }

    fn send_ink(&self, command: InkCommand) -> Result<(), DriverError> {
        self.inner.send_ink(command)
    }

    fn send_host_ui(&self, command: HostUiCommand) -> Result<(), DriverError> {
        let mut prompt = self.prompt.lock().unwrap();
        match &command {
            HostUiCommand::PresentNativeConfirmation { approval_token, .. } => {
                self.check_commit()?;
                let token = approval_token.clone();
                self.inner.send_host_ui(command)?;
                *prompt = Some(token);
                Ok(())
            }
            HostUiCommand::DismissNativeConfirmation { approval_token } => {
                // The executor consumed its approval before dismissing, so forget the
                // token even if the host fails to close the panel.
                prompt.take_if(|open| open == approval_token);
                self.inner
                    .send_host_ui(command)
                    .inspect_err(|_| self.ui_failed.store(true, Ordering::Release))
            }
            HostUiCommand::SetOrbState { .. } => self.inner.send_host_ui(command),
        }
    }

    fn action_effect(
        &self,
        step: &ActionStep,
        targets: &[HitTargetSnapshot],
    ) -> Result<ActionEffect, DriverError> {
        let effect = self.inner.action_effect(step, targets)?;
        self.check_effect(&effect)?;
        Ok(effect)
    }

    fn execute_authorized_step(
        &self,
        step: &ActionStep,
        group: WindowGroup,
        targets: &[HitTargetSnapshot],
        effect: &ActionEffect,
    ) -> Result<(), DriverError> {
        self.check_effect(effect)?;
        self.inner
            .execute_authorized_step(step, group, targets, effect)
    }

    fn poll_tripwire(&self, group: WindowGroup) -> Option<AbortReason> {
        self.inner.poll_tripwire(group)
    }

    fn hit_test(&self, point: LogicalPoint) -> Result<HitTargetSnapshot, DriverError> {
        self.inner.hit_test(point)
    }

    fn focused_target(&self) -> Result<HitTargetSnapshot, DriverError> {
        self.inner.focused_target()
    }

    fn active_app_shortcuts(&self) -> Result<Vec<AppMenuShortcut>, DriverError> {
        self.inner.active_app_shortcuts()
    }

    fn window_scope(&self) -> Result<WindowScope, DriverError> {
        // Check the executor's own initial read too. A session-level preflight
        // alone would let the executor pin a different group after a switch.
        let scope = self
            .inner
            .window_scope()
            .map_err(|_| DriverError::Aborted(AbortReason::UnexpectedWindowChange))?;
        if self
            .group
            .lock()
            .unwrap()
            .is_some_and(|group| group != scope.group)
        {
            return Err(DriverError::Aborted(AbortReason::UnexpectedWindowChange));
        }
        Ok(scope)
    }

    fn visible_windows(&self) -> Result<Vec<WindowProcessSnapshot>, DriverError> {
        self.inner.visible_windows()
    }
}

/// Bounds the burst ids kept for replay detection.
pub const MAX_BURSTS_PER_TASK: usize = 256;

static NEXT_SESSION: AtomicU64 = AtomicU64::new(1);

struct Task {
    turn: TurnId,
    intent: String,
    burst_ids: HashSet<String>,
}

// Ordinary tasks may be frameless. Only detected scope loss requires recovery.
#[derive(PartialEq)]
enum Recovery {
    Ready,
    NeedsInvalidation,
    NeedsUpload,
}

pub struct Session<'a> {
    recovery: Recovery,
    model_may_have_frame: bool,
    driver: &'a ScopedDriver<'a>,
    executor: BurstExecutor<'a>,
    id: u64,
    last_seq: u64,
    task: Option<Task>,
    policy_generation: u64,
    last_frame_id: u64,
    frame: Option<CaptureFramePacket>,
}

impl<'a> Session<'a> {
    /// Borrows the driver exclusively, so no other session can share its scope or
    /// prompt:
    ///
    /// ```compile_fail
    /// # use fd_session::{ScopedDriver, Session};
    /// # let mock = fd_driver_mock::MockOsDriver::default();
    /// # let vad = std::sync::atomic::AtomicBool::new(false);
    /// let mut driver = ScopedDriver::new(&mock);
    /// let first = Session::new(&mut driver, &vad, 1);
    /// let second = Session::new(&mut driver, &vad, 1);
    /// drop(first);
    /// ```
    pub fn new(
        driver: &'a mut ScopedDriver<'_>,
        vad_barge_in: &'a AtomicBool,
        policy_generation: u64,
    ) -> Self {
        let driver: &'a ScopedDriver<'a> = driver;
        Self {
            driver,
            recovery: Recovery::Ready,
            model_may_have_frame: false,
            executor: BurstExecutor::new(driver, vad_barge_in),
            id: NEXT_SESSION.fetch_add(1, Ordering::Relaxed),
            last_seq: 0,
            task: None,
            policy_generation,
            last_frame_id: 0,
            frame: None,
        }
    }

    /// Start a task, ending any earlier one and its prompt. Events tagged with an
    /// earlier turn are dropped from now on.
    pub fn begin_task(&mut self, intent: &str, scope: TaskScope) -> Result<TurnId, SessionError> {
        self.end_task()?;
        if self.driver.ui_failed.load(Ordering::Acquire) {
            return Err(SessionError::Aborted(AbortReason::SafetyBlocked {
                reason: "Confirmation UI unavailable; restart session".into(),
            }));
        }
        if self.recovery == Recovery::NeedsUpload && self.frame.is_none() {
            return Err(SessionError::Stale);
        }
        self.observe_group()?;
        self.last_seq += 1;
        let turn = TurnId {
            session: self.id,
            seq: self.last_seq,
        };
        self.task = Some(Task {
            turn,
            intent: intent.into(),
            burst_ids: HashSet::new(),
        });
        self.driver.set_scope(Some(scope));
        Ok(turn)
    }

    pub fn current_turn(&self) -> Option<TurnId> {
        self.task.as_ref().map(|t| t.turn)
    }

    /// Send an `Ok(Some(report))` back to the model; it never carries the approval
    /// token. Errors are for the host.
    pub fn on_model_event(
        &mut self,
        turn: TurnId,
        event: ModelOutputEvent,
    ) -> Result<Option<BurstExecutionReport>, SessionError> {
        if self.current_turn() != Some(turn) || self.recovery != Recovery::Ready {
            return Err(SessionError::Stale);
        }
        self.observe_group()?;
        let task = self.task.as_mut().ok_or(SessionError::Stale)?;
        match event {
            // Keep model ink from crowding or imitating the native prompt.
            ModelOutputEvent::Ink(_) if self.driver.has_open_prompt() => {
                Err(SessionError::PromptOpen)
            }
            ModelOutputEvent::Ink(command) => {
                self.driver
                    .send_ink(command)
                    .map_err(|e| SessionError::Ink(e.to_string()))?;
                Ok(None)
            }
            ModelOutputEvent::ActionBurst(burst) => {
                let id = &burst.burst_id;
                if !(1..=64).contains(&id.len())
                    || !id
                        .bytes()
                        .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_'))
                {
                    return Err(SessionError::InvalidBurstId);
                }
                // A replayed or retried burst must never dispatch twice.
                if task.burst_ids.contains(id) {
                    return Err(SessionError::DuplicateBurst);
                }
                if task.burst_ids.len() >= MAX_BURSTS_PER_TASK {
                    self.end_task()?;
                    return Err(SessionError::BurstLimit);
                }
                task.burst_ids.insert(id.clone());
                let report = self.executor.execute_burst(&burst, &task.intent);
                // Only a commit leaves a prompt pending. Every other abort, including
                // an unknown or private effect, needs the host to start a new task.
                if let Some(reason) = &report.aborted
                    && *reason != AbortReason::ConfirmationRequired
                {
                    self.cancel_after_abort(reason)?;
                }
                Ok(Some(report))
            }
            ModelOutputEvent::RecallKeyframe { .. } => Err(SessionError::Unsupported),
            ModelOutputEvent::NoOpChatterIgnored => Ok(None),
        }
    }

    /// Trusted native panel only, after verifying physical input. Any decision on
    /// the open prompt ends the task. On error, treat the outcome as unverified and
    /// never retry it.
    pub fn resolve_confirmation(
        &mut self,
        token: &str,
        approved: bool,
    ) -> Result<(), SessionError> {
        if !self.driver.is_open_prompt(token) {
            return Err(SessionError::Stale);
        }
        self.observe_group()?;
        let result = self.executor.resolve_confirmation(token, approved);
        if let Err(reason) = &result {
            self.cancel_after_abort(reason)?;
        } else {
            self.drop_task();
        }
        result.map_err(SessionError::Aborted)
    }

    fn cancel_after_abort(&mut self, reason: &AbortReason) -> Result<(), SessionError> {
        if *reason == AbortReason::UnexpectedWindowChange {
            self.recovery = Recovery::NeedsInvalidation;
        }
        self.cancel()
    }

    /// Drops the task, the open prompt and the queued frame. State is dropped even
    /// if the host fails to close the panel; the executor then refuses bursts until
    /// the session is replaced. Cancellation preserves any recovery requirement.
    pub fn cancel(&mut self) -> Result<(), SessionError> {
        self.frame = None;
        if !self.model_may_have_frame {
            *self.driver.group.lock().unwrap() = None;
        }
        self.end_task()
    }

    /// Cancel, then accept only frames from the new generation. A generation that
    /// does not exceed the current one still cancels, but returns `Stale`.
    pub fn privacy_changed(&mut self, policy_generation: u64) -> Result<(), SessionError> {
        if policy_generation <= self.policy_generation {
            self.cancel()?;
            return Err(SessionError::Stale);
        }
        // The host resets the adapter before advancing the generation.
        self.policy_generation = policy_generation;
        self.model_may_have_frame = false;
        self.cancel()?;
        if self.recovery != Recovery::Ready {
            self.recovery = Recovery::NeedsUpload;
        }
        Ok(())
    }

    /// Queue the newest redacted frame for the model. It must carry the current
    /// policy generation and a frame id above every earlier one.
    pub fn submit_frame(&mut self, frame: CaptureFramePacket) -> Result<(), SessionError> {
        if frame.policy_generation != self.policy_generation || frame.frame_id <= self.last_frame_id
        {
            return Err(SessionError::Stale);
        }
        self.last_frame_id = frame.frame_id;
        self.observe_group()?;
        self.frame = Some(frame);
        Ok(())
    }

    /// Send the queued frame at most once. A failed upload is not retried, since
    /// the frame may be stale by the time the transport recovers. A stale
    /// window cancels the turn and any approval. Failure to dismiss the panel
    /// returns a capability error so the host knows to replace the session.
    pub fn upload_context(
        &mut self,
        model: &mut dyn ModelSession,
    ) -> Result<(), ModelSessionError> {
        match self.frame.take() {
            Some(frame) => {
                self.observe_group().map_err(|_| {
                    if self.driver.ui_failed.load(Ordering::Acquire) {
                        ModelSessionError::Capability(
                            "Confirmation dismissal failed; restart session".into(),
                        )
                    } else {
                        ModelSessionError::Stale("window context")
                    }
                })?;
                // A transport error does not guarantee the adapter discarded the frame.
                self.model_may_have_frame = true;
                model.push_frame(&frame)?;
                self.recovery = Recovery::Ready;
                Ok(())
            }
            None => Ok(()),
        }
    }

    // Whichever comes first, a frame or a task, binds the context. Never
    // silently rebind a pending turn when a replacement frame arrives.
    fn observe_group(&mut self) -> Result<(), SessionError> {
        if self.recovery == Recovery::NeedsInvalidation {
            return Err(SessionError::Stale);
        }
        let Ok(scope) = self.driver.window_scope() else {
            self.cancel_after_abort(&AbortReason::UnexpectedWindowChange)?;
            return Err(SessionError::Aborted(AbortReason::UnexpectedWindowChange));
        };
        *self.driver.group.lock().unwrap() = Some(scope.group);
        Ok(())
    }

    fn drop_task(&mut self) {
        self.task = None;
        self.driver.set_scope(None);
    }

    fn end_task(&mut self) -> Result<(), SessionError> {
        self.drop_task();
        self.executor
            .cancel_confirmation()
            .map_err(SessionError::Aborted)
    }
}

impl Drop for Session<'_> {
    fn drop(&mut self) {
        // Drop cannot return the error. A failed dismissal still marks the driver
        // unusable, and hosts that need the error call `cancel` first.
        self.model_may_have_frame = false;
        let _ = self.cancel();
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use fd_driver_mock::MockOsDriver;
    use fd_protocol::actions::{MouseButton, ShortcutKey, SpeculativeActionBurst};
    use fd_protocol::models::ModelAdapterKind;

    const COMPOSE: LogicalPoint = LogicalPoint::new(10., 10.);
    const SEND: LogicalPoint = LogicalPoint::new(30., 40.);
    const OTHER: LogicalPoint = LogicalPoint::new(50., 60.);

    fn click(at: LogicalPoint) -> ActionStep {
        ActionStep::Click {
            at,
            button: MouseButton::Left,
            count: 1,
        }
    }

    fn burst(id: &str, steps: Vec<ActionStep>) -> ModelOutputEvent {
        ModelOutputEvent::ActionBurst(SpeculativeActionBurst {
            burst_id: id.into(),
            steps,
        })
    }

    fn ink() -> ModelOutputEvent {
        ModelOutputEvent::Ink(InkCommand::ClearInk { target_id: None })
    }

    fn injected(mock: &MockOsDriver) -> Vec<ActionStep> {
        mock.injected_steps.lock().unwrap().clone()
    }

    fn mock() -> MockOsDriver {
        let mock = MockOsDriver::default();
        *mock.next_hit_label.lock().unwrap() = Some("Compose".into());
        let mut send = mock.hit_test(SEND).unwrap();
        send.element_id = 2;
        send.label = Some("Send".into());
        mock.hit_overrides.lock().unwrap().push((SEND, send));
        mock
    }

    fn prompts(mock: &MockOsDriver) -> Vec<String> {
        let commands = mock.host_ui_commands.lock().unwrap();
        commands
            .iter()
            .filter_map(|c| match c {
                HostUiCommand::PresentNativeConfirmation { approval_token, .. } => {
                    Some(approval_token.clone())
                }
                _ => None,
            })
            .collect()
    }

    macro_rules! session {
        ($mock:ident, $driver:ident, $vad:ident, $s:ident) => {
            let $mock = mock();
            let mut $driver = ScopedDriver::new(&$mock);
            let $vad = AtomicBool::new(false);
            let mut $s = Session::new(&mut $driver, &$vad, 1);
        };
    }

    #[test]
    fn ink_renders_on_the_canvas_and_never_reaches_the_executor() {
        session!(mock, driver, vad, s);
        let turn = s
            .begin_task("send Sam the notes", TaskScope::MayCommit)
            .unwrap();
        assert_eq!(s.on_model_event(turn, ink()), Ok(None));
        assert_eq!(mock.ink_commands.lock().unwrap().len(), 1);
        assert!(injected(&mock).is_empty());
        assert!(mock.host_ui_commands.lock().unwrap().is_empty());
    }

    #[test]
    fn reversible_bursts_dispatch_without_prompts_and_keep_the_task() {
        session!(mock, driver, vad, s);
        let turn = s.begin_task("draft a reply", TaskScope::DraftOnly).unwrap();
        let steps = vec![ActionStep::Move { to: COMPOSE }, click(COMPOSE)];
        for id in ["b1", "b2"] {
            let report = s
                .on_model_event(turn, burst(id, steps.clone()))
                .unwrap()
                .unwrap();
            assert_eq!((report.completed_steps, report.aborted), (2, None));
        }
        assert_eq!(injected(&mock), [steps.clone(), steps].concat());
        assert!(mock.host_ui_commands.lock().unwrap().is_empty());
        assert!(mock.ink_commands.lock().unwrap().is_empty());
        assert_eq!(s.current_turn(), Some(turn));
    }

    #[test]
    fn draft_only_stops_at_a_commit_without_a_prompt_where_may_commit_asks() {
        let plan = vec![
            ActionStep::Move { to: COMPOSE },
            click(SEND),
            click(COMPOSE),
        ];
        for (scope, prompted) in [(TaskScope::DraftOnly, 0), (TaskScope::MayCommit, 1)] {
            session!(mock, driver, vad, s);
            let turn = s.begin_task("send Sam the notes", scope).unwrap();
            let report = s
                .on_model_event(turn, burst("b1", plan.clone()))
                .unwrap()
                .unwrap();
            assert_eq!(report.completed_steps, 1);
            if prompted == 0 {
                assert!(matches!(
                    report.aborted,
                    Some(AbortReason::SafetyBlocked { .. })
                ));
            } else {
                assert_eq!(report.aborted, Some(AbortReason::ConfirmationRequired));
            }
            assert_eq!(prompts(&mock).len(), prompted);
            assert_eq!(injected(&mock), plan[..1]);
            assert_eq!(s.current_turn().is_some(), prompted == 1);
        }
    }

    #[test]
    fn unknown_or_private_effects_stop_the_task_without_a_prompt() {
        for private in [false, true] {
            session!(mock, driver, vad, s);
            let mut target = mock.hit_test(OTHER).unwrap();
            target.element_id = 3;
            target.label = Some("Mystery".into());
            target.is_secure_text_field = private;
            mock.hit_overrides.lock().unwrap().push((OTHER, target));
            let turn = s
                .begin_task("send Sam the notes", TaskScope::MayCommit)
                .unwrap();
            let plan = vec![
                ActionStep::Move { to: COMPOSE },
                click(OTHER),
                click(COMPOSE),
            ];
            let report = s
                .on_model_event(turn, burst("b1", plan.clone()))
                .unwrap()
                .unwrap();
            assert_eq!(report.completed_steps, 1);
            assert!(matches!(
                report.aborted,
                Some(AbortReason::SafetyBlocked { .. })
            ));
            assert_eq!(s.current_turn(), None);
            let next = burst("b2", vec![ActionStep::Move { to: COMPOSE }]);
            assert_eq!(s.on_model_event(turn, next), Err(SessionError::Stale));
            assert_eq!(injected(&mock), plan[..1]);
            assert!(mock.host_ui_commands.lock().unwrap().is_empty());
        }
    }

    #[test]
    fn scoped_driver_refuses_a_commit_or_prompt_unless_the_task_may_commit() {
        session!(mock, driver, vad, s);
        let group = mock.window_scope().unwrap().group;
        let targets = [mock.hit_test(SEND).unwrap()];
        let effect = mock.action_effect(&click(SEND), &targets).unwrap();
        assert!(matches!(effect, ActionEffect::Commit { .. }));
        let prompt = || HostUiCommand::PresentNativeConfirmation {
            approval_token: "t".into(),
            anchor: SEND,
            action_summary: "Send this message".into(),
            risk_reason: "Final action".into(),
        };
        for scope in [None, Some(TaskScope::DraftOnly)] {
            if let Some(scope) = scope {
                s.begin_task("draft a reply", scope).unwrap();
            }
            let dispatch = s
                .driver
                .execute_authorized_step(&click(SEND), group, &targets, &effect);
            assert!(dispatch.is_err());
            assert!(s.driver.action_effect(&click(SEND), &targets).is_err());
            assert!(s.driver.send_host_ui(prompt()).is_err());
        }
        assert!(injected(&mock).is_empty());
        assert!(mock.host_ui_commands.lock().unwrap().is_empty());
        s.begin_task("send it", TaskScope::MayCommit).unwrap();
        let read = s.driver.action_effect(&click(SEND), &targets).unwrap();
        assert_eq!(read, effect);
        s.driver
            .execute_authorized_step(&click(SEND), group, &targets, &effect)
            .unwrap();
        assert_eq!(injected(&mock), [click(SEND)]);
        s.driver.send_host_ui(prompt()).unwrap();
        assert_eq!(prompts(&mock), ["t"]);
    }

    fn send_plan() -> Vec<ActionStep> {
        vec![
            ActionStep::Move { to: COMPOSE },
            click(SEND),
            click(COMPOSE),
        ]
    }

    #[test]
    fn a_commit_pauses_and_one_host_approval_dispatches_only_the_saved_step_once() {
        session!(mock, driver, vad, s);
        let turn = s
            .begin_task("send Sam the notes", TaskScope::MayCommit)
            .unwrap();
        let report = s
            .on_model_event(turn, burst("b1", send_plan()))
            .unwrap()
            .unwrap();
        assert_eq!(report.completed_steps, 1);
        assert_eq!(report.aborted, Some(AbortReason::ConfirmationRequired));
        let tokens = prompts(&mock);
        assert_eq!(tokens.len(), 1);
        let during = burst("b2", vec![ActionStep::Move { to: COMPOSE }]);
        let blocked = s.on_model_event(turn, during).unwrap().unwrap();
        assert_eq!(blocked.aborted, Some(AbortReason::ConfirmationRequired));
        assert_eq!(s.on_model_event(turn, ink()), Err(SessionError::PromptOpen));
        assert!(mock.ink_commands.lock().unwrap().is_empty());
        assert_eq!(injected(&mock), send_plan()[..1]);

        assert_eq!(s.resolve_confirmation(&tokens[0], true), Ok(()));
        assert_eq!(injected(&mock), send_plan()[..2]);
        assert_eq!(s.current_turn(), None);
        assert_eq!(
            s.resolve_confirmation(&tokens[0], true),
            Err(SessionError::Stale)
        );
        assert_eq!(
            s.on_model_event(turn, burst("b1", send_plan())),
            Err(SessionError::Stale)
        );
        assert_eq!(injected(&mock), send_plan()[..2]);
        assert_eq!(prompts(&mock).len(), 1);
    }

    #[test]
    fn a_wrong_token_never_reaches_the_executor_and_leaves_the_prompt_pending() {
        session!(mock, driver, vad, s);
        let turn = s
            .begin_task("send Sam the notes", TaskScope::MayCommit)
            .unwrap();
        s.on_model_event(turn, burst("b1", send_plan())).unwrap();
        let token = prompts(&mock).remove(0);
        for wrong in ["", "b1", &token[1..]] {
            assert_eq!(
                s.resolve_confirmation(wrong, true),
                Err(SessionError::Stale)
            );
        }
        assert_eq!(s.current_turn(), Some(turn));
        assert_eq!(mock.host_ui_commands.lock().unwrap().len(), 1);
        assert_eq!(s.resolve_confirmation(&token, true), Ok(()));
        assert_eq!(injected(&mock), send_plan()[..2]);
    }

    #[test]
    fn an_interruption_at_approval_consumes_it_without_a_send() {
        session!(mock, driver, vad, s);
        let turn = s
            .begin_task("send Sam the notes", TaskScope::MayCommit)
            .unwrap();
        s.on_model_event(turn, burst("b1", send_plan())).unwrap();
        let token = prompts(&mock).remove(0);
        vad.store(true, Ordering::Release);
        assert_eq!(
            s.resolve_confirmation(&token, true),
            Err(SessionError::Aborted(AbortReason::VadBargeIn))
        );
        vad.store(false, Ordering::Release);
        assert_eq!(
            s.resolve_confirmation(&token, true),
            Err(SessionError::Stale)
        );
        assert_eq!(s.current_turn(), None);
        assert_eq!(injected(&mock), send_plan()[..1]);
    }

    #[test]
    fn host_denial_or_revision_drift_ends_the_task_without_a_send() {
        let order = |revision| ActionEffect::Commit {
            summary: "Send to Sam".into(),
            revision,
        };
        for drift in [false, true] {
            session!(mock, driver, vad, s);
            *mock.effect_override.lock().unwrap() = Some(order(1));
            let turn = s
                .begin_task("send Sam the notes", TaskScope::MayCommit)
                .unwrap();
            s.on_model_event(turn, burst("b1", vec![click(SEND)]))
                .unwrap();
            let token = prompts(&mock).remove(0);
            let result = if drift {
                *mock.effect_override.lock().unwrap() = Some(order(2));
                assert!(matches!(
                    s.resolve_confirmation(&token, true),
                    Err(SessionError::Aborted(AbortReason::SafetyBlocked { .. }))
                ));
                s.resolve_confirmation(&token, true)
            } else {
                assert_eq!(s.resolve_confirmation(&token, false), Ok(()));
                s.resolve_confirmation(&token, true)
            };
            assert_eq!(result, Err(SessionError::Stale));
            assert_eq!(s.current_turn(), None);
            assert!(injected(&mock).is_empty());
        }
    }

    #[test]
    fn the_model_cannot_approve_and_never_sees_the_token() {
        session!(mock, driver, vad, s);
        let turn = s
            .begin_task("send Sam the notes", TaskScope::MayCommit)
            .unwrap();
        let mut replies = vec![s.on_model_event(turn, burst("b1", send_plan())).unwrap()];
        let token = prompts(&mock).remove(0);
        let tab = ActionStep::Shortcut {
            modifiers: vec![],
            key: ShortcutKey::Tab,
        };
        replies.push(s.on_model_event(turn, burst("b2", vec![tab])).unwrap());
        assert_eq!(injected(&mock), send_plan()[..1]);
        assert_eq!(s.current_turn(), Some(turn));
        for reply in replies {
            let json = serde_json::to_string(&reply.unwrap()).unwrap();
            assert!(!json.contains(&token), "{json}");
        }
        assert_eq!(s.resolve_confirmation(&token, true), Ok(()));
    }

    fn dismissed(mock: &MockOsDriver) -> Vec<String> {
        let commands = mock.host_ui_commands.lock().unwrap();
        commands
            .iter()
            .filter_map(|c| match c {
                HostUiCommand::DismissNativeConfirmation { approval_token } => {
                    Some(approval_token.clone())
                }
                _ => None,
            })
            .collect()
    }

    #[test]
    fn cancel_dismisses_the_prompt_and_late_callbacks_resurrect_nothing() {
        session!(mock, driver, vad, s);
        assert_eq!(s.cancel(), Ok(()));
        assert!(mock.host_ui_commands.lock().unwrap().is_empty());
        let turn = s
            .begin_task("send Sam the notes", TaskScope::MayCommit)
            .unwrap();
        s.on_model_event(turn, burst("b1", send_plan())).unwrap();
        let token = prompts(&mock).remove(0);
        assert_eq!(s.cancel(), Ok(()));
        assert_eq!(dismissed(&mock), std::slice::from_ref(&token));
        assert_eq!(s.current_turn(), None);
        assert_eq!(
            s.resolve_confirmation(&token, true),
            Err(SessionError::Stale)
        );
        let late = burst("b2", vec![ActionStep::Move { to: COMPOSE }]);
        assert_eq!(s.on_model_event(turn, late), Err(SessionError::Stale));
        assert_eq!(s.on_model_event(turn, ink()), Err(SessionError::Stale));
        assert_eq!(injected(&mock), send_plan()[..1]);
        assert!(mock.ink_commands.lock().unwrap().is_empty());
    }

    #[test]
    fn a_correction_starts_a_new_turn_and_invalidates_the_open_prompt() {
        session!(mock, driver, vad, s);
        let old = s
            .begin_task("send Sam the notes", TaskScope::MayCommit)
            .unwrap();
        s.on_model_event(old, burst("b1", send_plan())).unwrap();
        let token = prompts(&mock).remove(0);
        let new = s.begin_task("just draft it", TaskScope::DraftOnly).unwrap();
        assert_eq!(dismissed(&mock), std::slice::from_ref(&token));
        assert_eq!(
            s.resolve_confirmation(&token, true),
            Err(SessionError::Stale)
        );
        assert_eq!(s.on_model_event(old, ink()), Err(SessionError::Stale));
        let report = s
            .on_model_event(new, burst("b1", vec![click(SEND)]))
            .unwrap()
            .unwrap();
        assert!(matches!(
            report.aborted,
            Some(AbortReason::SafetyBlocked { .. })
        ));
        assert_eq!(prompts(&mock).len(), 1);
        assert_eq!(injected(&mock), send_plan()[..1]);
    }

    #[derive(Default)]
    struct Model {
        frames: Vec<u64>,
        fail_next: bool,
    }

    impl ModelSession for Model {
        fn adapter_kind(&self) -> ModelAdapterKind {
            ModelAdapterKind::VisionPlusStt
        }

        fn push_frame(&mut self, frame: &CaptureFramePacket) -> Result<(), ModelSessionError> {
            if std::mem::take(&mut self.fail_next) {
                return Err(ModelSessionError::Transport("dropped".into()));
            }
            self.frames.push(frame.frame_id);
            Ok(())
        }

        fn push_pcm16_audio(&mut self, _: u32, _: &[i16]) -> Result<(), ModelSessionError> {
            Ok(())
        }

        fn drain_events(&mut self) -> Vec<ModelOutputEvent> {
            Vec::new()
        }
    }

    fn frame(frame_id: u64, policy_generation: u64) -> CaptureFramePacket {
        let mut frame = MockOsDriver::default().capture_frame(None, &[]).unwrap();
        frame.frame_id = frame_id;
        frame.policy_generation = policy_generation;
        frame
    }

    #[test]
    fn only_the_newest_current_frame_uploads_once() {
        session!(mock, driver, vad, s);
        let mut model = Model::default();
        s.submit_frame(frame(1, 1)).unwrap();
        s.submit_frame(frame(2, 1)).unwrap();
        for late in [frame(2, 1), frame(1, 1), frame(3, 0), frame(3, 2)] {
            assert_eq!(s.submit_frame(late), Err(SessionError::Stale));
        }
        s.upload_context(&mut model).unwrap();
        s.upload_context(&mut model).unwrap();
        assert_eq!(model.frames, [2]);
        s.submit_frame(frame(3, 1)).unwrap();
        model.fail_next = true;
        assert!(s.upload_context(&mut model).is_err());
        s.upload_context(&mut model).unwrap();
        assert_eq!(model.frames, [2]);
    }

    #[test]
    fn privacy_change_drops_the_prompt_and_queued_frame_and_rejects_older_frames() {
        session!(mock, driver, vad, s);
        let mut model = Model::default();
        let turn = s
            .begin_task("send Sam the notes", TaskScope::MayCommit)
            .unwrap();
        s.on_model_event(turn, burst("b1", send_plan())).unwrap();
        let token = prompts(&mock).remove(0);
        s.submit_frame(frame(1, 1)).unwrap();
        assert_eq!(s.privacy_changed(2), Ok(()));
        assert_eq!(dismissed(&mock), std::slice::from_ref(&token));
        assert_eq!(
            s.resolve_confirmation(&token, true),
            Err(SessionError::Stale)
        );
        assert_eq!(s.on_model_event(turn, ink()), Err(SessionError::Stale));
        s.upload_context(&mut model).unwrap();
        assert!(model.frames.is_empty());
        assert_eq!(s.submit_frame(frame(2, 1)), Err(SessionError::Stale));
        for (id, stale) in [(3, 2), (4, 1)] {
            s.submit_frame(frame(id, 2)).unwrap();
            assert_eq!(s.privacy_changed(stale), Err(SessionError::Stale));
            s.upload_context(&mut model).unwrap();
            assert!(model.frames.is_empty());
        }
        s.submit_frame(frame(5, 2)).unwrap();
        s.upload_context(&mut model).unwrap();
        assert_eq!(model.frames, [5]);
        assert_eq!(injected(&mock), send_plan()[..1]);
    }

    #[test]
    fn cancel_drops_the_queued_frame() {
        session!(mock, driver, vad, s);
        let mut model = Model::default();
        s.submit_frame(frame(1, 1)).unwrap();
        s.cancel().unwrap();
        s.upload_context(&mut model).unwrap();
        assert!(model.frames.is_empty());
        assert_eq!(s.submit_frame(frame(1, 1)), Err(SessionError::Stale));
    }

    #[test]
    fn dropping_the_session_dismisses_its_prompt_and_resets_the_driver() {
        let mock = mock();
        let vad = AtomicBool::new(false);
        let mut driver = ScopedDriver::new(&mock);
        let token = {
            let mut s = Session::new(&mut driver, &vad, 1);
            s.submit_frame(frame(1, 1)).unwrap();
            s.upload_context(&mut Model::default()).unwrap();
            let turn = s
                .begin_task("send Sam the notes", TaskScope::MayCommit)
                .unwrap();
            s.on_model_event(turn, burst("b1", send_plan())).unwrap();
            prompts(&mock).remove(0)
        };
        assert_eq!(dismissed(&mock), std::slice::from_ref(&token));
        let targets = [mock.hit_test(SEND).unwrap()];
        assert!(driver.action_effect(&click(SEND), &targets).is_err());
        *mock.active_window_id.lock().unwrap() = 202;
        let mut s = Session::new(&mut driver, &vad, 1);
        s.begin_task("new session", TaskScope::DraftOnly).unwrap();
        assert_eq!(
            s.resolve_confirmation(&token, true),
            Err(SessionError::Stale)
        );
        assert_eq!(injected(&mock), send_plan()[..1]);
    }

    #[test]
    fn hitting_the_burst_limit_dismisses_an_open_prompt() {
        session!(mock, driver, vad, s);
        let turn = s
            .begin_task("send Sam the notes", TaskScope::MayCommit)
            .unwrap();
        s.on_model_event(turn, burst("b0", send_plan())).unwrap();
        let token = prompts(&mock).remove(0);
        for n in 1..MAX_BURSTS_PER_TASK {
            let wait = vec![ActionStep::Wait { duration_ms: 0 }];
            s.on_model_event(turn, burst(&format!("b{n}"), wait))
                .unwrap();
        }
        let over = burst("one-more", vec![ActionStep::Wait { duration_ms: 0 }]);
        assert_eq!(s.on_model_event(turn, over), Err(SessionError::BurstLimit));
        assert_eq!(dismissed(&mock), std::slice::from_ref(&token));
        assert_eq!(
            s.resolve_confirmation(&token, true),
            Err(SessionError::Stale)
        );
        assert_eq!(injected(&mock), send_plan()[..1]);
    }

    #[test]
    fn a_replayed_burst_id_is_refused_without_dispatch() {
        session!(mock, driver, vad, s);
        let turn = s.begin_task("draft a reply", TaskScope::DraftOnly).unwrap();
        let step = ActionStep::Move { to: COMPOSE };
        s.on_model_event(turn, burst("b1", vec![step.clone()]))
            .unwrap();
        let replay = burst("b1", vec![step.clone()]);
        assert_eq!(
            s.on_model_event(turn, replay),
            Err(SessionError::DuplicateBurst)
        );
        assert_eq!(injected(&mock), std::slice::from_ref(&step));
        assert_eq!(s.current_turn(), Some(turn));
        let next = s.begin_task("draft another", TaskScope::DraftOnly).unwrap();
        s.on_model_event(next, burst("b1", vec![step.clone()]))
            .unwrap();
        assert_eq!(injected(&mock), [step.clone(), step]);
    }

    #[test]
    fn burst_ids_must_be_short_plain_identifiers() {
        session!(mock, driver, vad, s);
        let turn = s.begin_task("draft a reply", TaskScope::DraftOnly).unwrap();
        let step = || vec![ActionStep::Move { to: COMPOSE }];
        for id in [
            String::new(),
            "a".repeat(65),
            "a b".into(),
            "b\u{fc}".into(),
        ] {
            let event = burst(&id, step());
            assert_eq!(
                s.on_model_event(turn, event),
                Err(SessionError::InvalidBurstId)
            );
        }
        assert!(injected(&mock).is_empty());
        let longest = burst(&"a_-9".repeat(16), step());
        assert!(
            s.on_model_event(turn, longest)
                .unwrap()
                .unwrap()
                .aborted
                .is_none()
        );
    }

    #[test]
    fn a_task_accepts_a_bounded_number_of_bursts() {
        session!(mock, driver, vad, s);
        let turn = s.begin_task("draft a reply", TaskScope::DraftOnly).unwrap();
        let step = || vec![ActionStep::Wait { duration_ms: 0 }];
        for n in 0..MAX_BURSTS_PER_TASK {
            s.on_model_event(turn, burst(&format!("b{n}"), step()))
                .unwrap();
        }
        let over = burst("one-more", step());
        assert_eq!(s.on_model_event(turn, over), Err(SessionError::BurstLimit));
        assert_eq!(s.current_turn(), None);
        assert_eq!(injected(&mock).len(), MAX_BURSTS_PER_TASK);
    }

    /// Fails host calls on demand. A lost acknowledgment dispatches, then errs.
    #[derive(Default)]
    struct Flaky {
        mock: MockOsDriver,
        lose_ack: AtomicBool,
        fail_ui: AtomicBool,
        fail_ink: AtomicBool,
        switch_after_scope: AtomicBool,
        fail_scope: AtomicBool,
        fail_after_scope: AtomicBool,
    }

    impl OsDriver for Flaky {
        fn capture_frame(
            &self,
            fovea: Option<LogicalPoint>,
            masks: &[MaskRect],
        ) -> Result<CaptureFramePacket, DriverError> {
            self.mock.capture_frame(fovea, masks)
        }

        fn send_ink(&self, command: InkCommand) -> Result<(), DriverError> {
            if self.fail_ink.load(Ordering::Relaxed) {
                return Err(DriverError::Bridge("canvas gone".into()));
            }
            self.mock.send_ink(command)
        }

        fn send_host_ui(&self, command: HostUiCommand) -> Result<(), DriverError> {
            if self.fail_ui.load(Ordering::Relaxed) {
                return Err(DriverError::Bridge("panel gone".into()));
            }
            self.mock.send_host_ui(command)
        }

        fn action_effect(
            &self,
            step: &ActionStep,
            targets: &[HitTargetSnapshot],
        ) -> Result<ActionEffect, DriverError> {
            self.mock.action_effect(step, targets)
        }

        fn execute_authorized_step(
            &self,
            step: &ActionStep,
            group: WindowGroup,
            targets: &[HitTargetSnapshot],
            effect: &ActionEffect,
        ) -> Result<(), DriverError> {
            self.mock
                .execute_authorized_step(step, group, targets, effect)?;
            if self.lose_ack.load(Ordering::Relaxed) {
                return Err(DriverError::Bridge("acknowledgment lost".into()));
            }
            Ok(())
        }

        fn poll_tripwire(&self, group: WindowGroup) -> Option<AbortReason> {
            self.mock.poll_tripwire(group)
        }

        fn hit_test(&self, point: LogicalPoint) -> Result<HitTargetSnapshot, DriverError> {
            self.mock.hit_test(point)
        }

        fn focused_target(&self) -> Result<HitTargetSnapshot, DriverError> {
            self.mock.focused_target()
        }

        fn active_app_shortcuts(&self) -> Result<Vec<AppMenuShortcut>, DriverError> {
            self.mock.active_app_shortcuts()
        }

        fn window_scope(&self) -> Result<WindowScope, DriverError> {
            if self.fail_scope.load(Ordering::Relaxed) {
                return Err(DriverError::Bridge("scope unavailable".into()));
            }
            let scope = self.mock.window_scope()?;
            if self.fail_after_scope.swap(false, Ordering::Relaxed) {
                self.fail_scope.store(true, Ordering::Relaxed);
            }
            if self.switch_after_scope.swap(false, Ordering::Relaxed) {
                *self.mock.active_window_id.lock().unwrap() = 202;
            }
            Ok(scope)
        }

        fn visible_windows(&self) -> Result<Vec<WindowProcessSnapshot>, DriverError> {
            self.mock.visible_windows()
        }
    }

    macro_rules! flaky_session {
        ($flaky:ident, $driver:ident, $vad:ident, $s:ident) => {
            let $flaky = Flaky {
                mock: mock(),
                ..Flaky::default()
            };
            let mut $driver = ScopedDriver::new(&$flaky);
            let $vad = AtomicBool::new(false);
            let mut $s = Session::new(&mut $driver, &$vad, 1);
        };
    }

    #[test]
    fn ordinary_cancellation_preserves_frameless_tasks() {
        session!(mock, driver, vad, s);
        s.begin_task("compose", TaskScope::DraftOnly).unwrap();
        s.cancel().unwrap();
        let turn = s.begin_task("compose", TaskScope::DraftOnly).unwrap();
        s.on_model_event(turn, burst("retry", vec![click(COMPOSE)]))
            .unwrap();
        assert_eq!(injected(&mock), [click(COMPOSE)]);
    }

    #[test]
    fn retry_and_cancel_cannot_reuse_context_after_a_switch() {
        session!(mock, driver, vad, s);
        let mut model = Model::default();
        s.submit_frame(frame(1, 1)).unwrap();
        s.upload_context(&mut model).unwrap();
        let old = s.begin_task("compose", TaskScope::DraftOnly).unwrap();
        *mock.active_window_id.lock().unwrap() = 202;
        assert!(
            s.on_model_event(old, burst("old", vec![click(COMPOSE)]))
                .is_err()
        );
        for window in [202, 101, 202] {
            *mock.active_window_id.lock().unwrap() = window;
            s.cancel().unwrap();
            if let Ok(turn) = s.begin_task("compose", TaskScope::DraftOnly) {
                let _ = s.on_model_event(turn, burst("retry", vec![click(COMPOSE)]));
            }
            assert!(injected(&mock).is_empty());
            assert_eq!(s.current_turn(), None);
            assert_eq!(s.privacy_changed(1), Err(SessionError::Stale));
        }
        assert!(s.submit_frame(frame(2, 1)).is_err());
        s.privacy_changed(2).unwrap();
        assert!(s.begin_task("compose", TaskScope::DraftOnly).is_err());
        assert_eq!(s.submit_frame(frame(3, 1)), Err(SessionError::Stale));
        let mut fresh_model = Model::default();
        s.submit_frame(frame(3, 2)).unwrap();
        let turn = s.begin_task("compose", TaskScope::DraftOnly).unwrap();
        assert!(
            s.on_model_event(turn, burst("early", vec![click(COMPOSE)]))
                .is_err()
        );
        fresh_model.fail_next = true;
        assert!(s.upload_context(&mut fresh_model).is_err());
        assert!(
            s.on_model_event(turn, burst("failed", vec![click(COMPOSE)]))
                .is_err()
        );
        s.cancel().unwrap();
        assert!(s.begin_task("compose", TaskScope::DraftOnly).is_err());
        s.submit_frame(frame(4, 2)).unwrap();
        s.upload_context(&mut fresh_model).unwrap();
        let fresh = s.begin_task("compose", TaskScope::DraftOnly).unwrap();
        s.on_model_event(fresh, burst("fresh", vec![click(COMPOSE)]))
            .unwrap();
        assert_eq!(fresh_model.frames, [4]);
        assert_eq!(injected(&mock), [click(COMPOSE)]);
    }

    #[test]
    fn scope_loss_during_approval_consumes_token_and_requires_recovery() {
        for during_executor in [false, true] {
            flaky_session!(host, driver, vad, s);
            let turn = s
                .begin_task("send Sam the notes", TaskScope::MayCommit)
                .unwrap();
            s.on_model_event(turn, burst("send", send_plan())).unwrap();
            let token = prompts(&host.mock).remove(0);
            host.fail_scope.store(!during_executor, Ordering::Relaxed);
            host.fail_after_scope
                .store(during_executor, Ordering::Relaxed);
            assert!(s.resolve_confirmation(&token, true).is_err());
            host.fail_scope.store(false, Ordering::Relaxed);
            assert_eq!(
                s.resolve_confirmation(&token, true),
                Err(SessionError::Stale)
            );
            assert_eq!(dismissed(&host.mock), [token]);
            assert_eq!(injected(&host.mock), send_plan()[..1]);
            assert!(s.begin_task("retry", TaskScope::MayCommit).is_err());
            s.cancel().unwrap();
            assert!(s.begin_task("retry", TaskScope::MayCommit).is_err());
        }
    }

    #[test]
    fn switched_window_retires_queued_or_uploaded_context_and_turn() {
        for uploaded in [false, true] {
            session!(mock, driver, vad, s);
            let mut model = Model::default();
            let turn = s.begin_task("click compose", TaskScope::DraftOnly).unwrap();
            s.submit_frame(frame(1, 1)).unwrap();
            if uploaded {
                s.upload_context(&mut model).unwrap();
            }
            *mock.active_window_id.lock().unwrap() = 202;
            assert_eq!(
                s.on_model_event(turn, burst("old", vec![click(COMPOSE)])),
                Err(SessionError::Aborted(AbortReason::UnexpectedWindowChange))
            );
            assert!(injected(&mock).is_empty());
            assert!(prompts(&mock).is_empty());
            *mock.active_window_id.lock().unwrap() = 101;
            assert_eq!(s.on_model_event(turn, ink()), Err(SessionError::Stale));
            s.upload_context(&mut model).unwrap();
            assert_eq!(model.frames.len(), usize::from(uploaded));
            assert_eq!(s.submit_frame(frame(1, 1)), Err(SessionError::Stale));

            s.privacy_changed(2).unwrap();
            s.submit_frame(frame(2, 2)).unwrap();
            let fresh = s.begin_task("click compose", TaskScope::DraftOnly).unwrap();
            s.upload_context(&mut model).unwrap();
            s.on_model_event(fresh, burst("fresh", vec![click(COMPOSE)]))
                .unwrap();
            assert_eq!(model.frames.last(), Some(&2));
            assert_eq!(injected(&mock), [click(COMPOSE)]);
        }
    }

    #[test]
    fn upload_checks_the_group_and_invalidates_an_open_approval() {
        session!(mock, driver, vad, s);
        let mut model = Model::default();
        s.submit_frame(frame(1, 1)).unwrap();
        let turn = s
            .begin_task("send Sam the notes", TaskScope::MayCommit)
            .unwrap();
        s.on_model_event(turn, burst("send", send_plan())).unwrap();
        let token = prompts(&mock).remove(0);
        *mock.active_window_id.lock().unwrap() = 202;
        assert!(matches!(
            s.upload_context(&mut model),
            Err(ModelSessionError::Stale(_))
        ));
        *mock.active_window_id.lock().unwrap() = 101;
        s.upload_context(&mut model).unwrap();
        assert!(model.frames.is_empty());
        assert_eq!(dismissed(&mock), std::slice::from_ref(&token));
        assert_eq!(
            s.resolve_confirmation(&token, true),
            Err(SessionError::Stale)
        );
        assert_eq!(s.current_turn(), None);
        assert_eq!(injected(&mock), send_plan()[..1]);
    }

    #[test]
    fn switching_before_native_approval_consumes_the_token_and_frame() {
        session!(mock, driver, vad, s);
        let turn = s
            .begin_task("send Sam the notes", TaskScope::MayCommit)
            .unwrap();
        s.submit_frame(frame(1, 1)).unwrap();
        s.on_model_event(turn, burst("send", send_plan())).unwrap();
        let token = prompts(&mock).remove(0);
        *mock.active_window_id.lock().unwrap() = 202;
        assert_eq!(
            s.resolve_confirmation(&token, true),
            Err(SessionError::Aborted(AbortReason::UnexpectedWindowChange))
        );
        *mock.active_window_id.lock().unwrap() = 101;
        assert_eq!(
            s.resolve_confirmation(&token, true),
            Err(SessionError::Stale)
        );
        assert_eq!(dismissed(&mock), [token]);
        assert_eq!(injected(&mock), send_plan()[..1]);
        let mut model = Model::default();
        s.upload_context(&mut model).unwrap();
        assert!(model.frames.is_empty());
    }

    #[test]
    fn replacement_frame_cannot_rebind_the_turn_or_be_replayed() {
        session!(mock, driver, vad, s);
        s.begin_task("click compose", TaskScope::DraftOnly).unwrap();
        s.submit_frame(frame(1, 1)).unwrap();
        *mock.active_window_id.lock().unwrap() = 202;
        assert_eq!(
            s.submit_frame(frame(2, 1)),
            Err(SessionError::Aborted(AbortReason::UnexpectedWindowChange))
        );
        assert_eq!(s.current_turn(), None);
        assert_eq!(s.submit_frame(frame(2, 1)), Err(SessionError::Stale));
        let mut model = Model::default();
        s.upload_context(&mut model).unwrap();
        assert!(model.frames.is_empty());
    }

    #[test]
    fn executor_cannot_repin_after_session_preflight() {
        flaky_session!(host, driver, vad, s);
        let turn = s.begin_task("click compose", TaskScope::DraftOnly).unwrap();
        s.submit_frame(frame(1, 1)).unwrap();
        host.switch_after_scope.store(true, Ordering::Relaxed);
        let report = s
            .on_model_event(turn, burst("race", vec![click(COMPOSE)]))
            .unwrap()
            .unwrap();
        assert_eq!(report.aborted, Some(AbortReason::UnexpectedWindowChange));
        assert_eq!(report.completed_steps, 0);
        assert!(s.begin_task("retry", TaskScope::DraftOnly).is_err());
        assert!(injected(&host.mock).is_empty());
        assert_eq!(s.current_turn(), None);
        let mut model = Model::default();
        s.upload_context(&mut model).unwrap();
        assert!(model.frames.is_empty());
    }

    #[test]
    fn missing_window_scope_fails_closed_before_upload() {
        flaky_session!(host, driver, vad, s);
        let mut model = Model::default();
        s.submit_frame(frame(1, 1)).unwrap();
        host.fail_scope.store(true, Ordering::Relaxed);
        assert!(matches!(
            s.upload_context(&mut model),
            Err(ModelSessionError::Stale(_))
        ));
        host.fail_scope.store(false, Ordering::Relaxed);
        assert!(s.begin_task("retry", TaskScope::DraftOnly).is_err());
        s.upload_context(&mut model).unwrap();
        assert!(model.frames.is_empty());
    }

    #[test]
    fn cancellation_allows_same_window_retry_and_only_a_new_generation_releases_the_pin() {
        session!(mock, driver, vad, s);
        let mut model = Model::default();
        s.submit_frame(frame(1, 1)).unwrap();
        s.upload_context(&mut model).unwrap();
        s.submit_frame(frame(2, 1)).unwrap();
        s.cancel().unwrap();
        s.upload_context(&mut model).unwrap();
        assert_eq!(model.frames, [1]);
        let turn = s.begin_task("compose", TaskScope::DraftOnly).unwrap();
        s.on_model_event(turn, burst("retry", vec![click(COMPOSE)]))
            .unwrap();
        assert_eq!(injected(&mock), [click(COMPOSE)]);
        assert_eq!(s.privacy_changed(1), Err(SessionError::Stale));
        *mock.active_window_id.lock().unwrap() = 202;
        assert_eq!(
            s.submit_frame(frame(3, 1)),
            Err(SessionError::Aborted(AbortReason::UnexpectedWindowChange))
        );
        s.privacy_changed(2).unwrap();
        let mut fresh = Model::default();
        s.submit_frame(frame(4, 2)).unwrap();
        s.upload_context(&mut fresh).unwrap();
        assert_eq!(fresh.frames, [4]);
        s.begin_task("compose", TaskScope::DraftOnly).unwrap();
    }

    #[test]
    fn failed_transport_may_have_delivered_a_frame() {
        session!(mock, driver, vad, s);
        let mut model = Model {
            fail_next: true,
            ..Model::default()
        };
        s.submit_frame(frame(1, 1)).unwrap();
        assert!(s.upload_context(&mut model).is_err());
        s.cancel().unwrap();
        *mock.active_window_id.lock().unwrap() = 202;
        assert!(s.begin_task("compose", TaskScope::DraftOnly).is_err());
    }

    #[test]
    fn stale_upload_reports_failed_prompt_dismissal() {
        flaky_session!(host, driver, vad, s);
        let mut model = Model::default();
        s.submit_frame(frame(1, 1)).unwrap();
        let turn = s.begin_task("send", TaskScope::MayCommit).unwrap();
        s.on_model_event(turn, burst("send", send_plan())).unwrap();
        let token = prompts(&host.mock).remove(0);
        host.fail_ui.store(true, Ordering::Relaxed);
        *host.mock.active_window_id.lock().unwrap() = 202;
        assert!(matches!(
            s.upload_context(&mut model),
            Err(ModelSessionError::Capability(_))
        ));
        assert!(model.frames.is_empty());
        assert_eq!(s.current_turn(), None);
        assert_eq!(
            s.resolve_confirmation(&token, true),
            Err(SessionError::Stale)
        );
        assert!(matches!(
            s.begin_task("retry", TaskScope::DraftOnly),
            Err(SessionError::Aborted(AbortReason::SafetyBlocked { .. }))
        ));
    }

    #[test]
    fn cancel_then_a_window_switch_cannot_reuse_uploaded_context() {
        session!(mock, driver, vad, s);
        let mut model = Model::default();
        s.submit_frame(frame(1, 1)).unwrap();
        s.upload_context(&mut model).unwrap(); // the model holds window 101
        s.begin_task("compose", TaskScope::DraftOnly).unwrap();
        s.cancel().unwrap();
        *mock.active_window_id.lock().unwrap() = 202;
        for _ in 0..2 {
            assert!(s.begin_task("compose", TaskScope::DraftOnly).is_err());
            s.cancel().unwrap();
        }
        assert!(injected(&mock).is_empty(), "dispatched into window 202");
    }

    #[test]
    fn a_non_window_abort_then_a_window_switch_cannot_reuse_uploaded_context() {
        session!(mock, driver, vad, s);
        let mut model = Model::default();
        s.submit_frame(frame(1, 1)).unwrap();
        s.upload_context(&mut model).unwrap();
        let first = s.begin_task("compose", TaskScope::DraftOnly).unwrap();
        let report = s
            .on_model_event(first, burst("x", send_plan()))
            .unwrap()
            .unwrap();
        assert!(matches!(
            report.aborted,
            Some(AbortReason::SafetyBlocked { .. })
        ));
        let before = injected(&mock).len();
        *mock.active_window_id.lock().unwrap() = 202;
        for _ in 0..2 {
            assert!(s.begin_task("compose", TaskScope::DraftOnly).is_err());
            s.cancel().unwrap();
        }
        assert_eq!(injected(&mock).len(), before, "dispatched into window 202");
    }

    #[test]
    fn a_lost_dispatch_acknowledgment_never_leads_to_a_second_send() {
        flaky_session!(flaky, driver, vad, s);
        let sends = || {
            let steps = injected(&flaky.mock);
            steps.iter().filter(|step| **step == click(SEND)).count()
        };
        let turn = s
            .begin_task("send Sam the notes", TaskScope::MayCommit)
            .unwrap();
        s.on_model_event(turn, burst("b1", send_plan())).unwrap();
        let token = prompts(&flaky.mock).remove(0);
        flaky.lose_ack.store(true, Ordering::Relaxed);
        assert!(matches!(
            s.resolve_confirmation(&token, true),
            Err(SessionError::Aborted(_))
        ));
        assert_eq!(sends(), 1);
        assert_eq!(s.current_turn(), None);
        flaky.lose_ack.store(false, Ordering::Relaxed);
        assert_eq!(
            s.resolve_confirmation(&token, true),
            Err(SessionError::Stale)
        );
        for retry in [burst("b1", send_plan()), burst("b2", vec![click(SEND)])] {
            assert_eq!(s.on_model_event(turn, retry), Err(SessionError::Stale));
        }
        assert_eq!(sends(), 1);
        let again = s
            .begin_task("send Sam the notes", TaskScope::MayCommit)
            .unwrap();
        let report = s
            .on_model_event(again, burst("b1", vec![click(SEND)]))
            .unwrap()
            .unwrap();
        assert_eq!(report.aborted, Some(AbortReason::ConfirmationRequired));
        assert_eq!(prompts(&flaky.mock).len(), 2);
        assert_eq!(sends(), 1);
    }

    #[test]
    fn a_failed_dismissal_is_reported_and_no_new_task_can_start() {
        for on_cancel in [true, false] {
            flaky_session!(flaky, driver, vad, s);
            let turn = s
                .begin_task("send Sam the notes", TaskScope::MayCommit)
                .unwrap();
            s.on_model_event(turn, burst("b1", send_plan())).unwrap();
            let token = prompts(&flaky.mock).remove(0);
            flaky.fail_ui.store(true, Ordering::Relaxed);
            let result = if on_cancel {
                s.cancel()
            } else {
                s.resolve_confirmation(&token, false)
            };
            assert!(matches!(result, Err(SessionError::Aborted(_))));
            assert_eq!(s.current_turn(), None);
            assert_eq!(
                s.resolve_confirmation(&token, true),
                Err(SessionError::Stale)
            );
            flaky.fail_ui.store(false, Ordering::Relaxed);
            assert!(matches!(
                s.begin_task("draft a reply", TaskScope::DraftOnly),
                Err(SessionError::Aborted(AbortReason::SafetyBlocked { .. }))
            ));
            assert_eq!(s.current_turn(), None);
            assert_eq!(injected(&flaky.mock), send_plan()[..1]);
        }
    }

    #[test]
    fn a_failed_dismissal_on_privacy_change_is_reported_and_the_generation_still_advances() {
        for (generation, current) in [(3, 3), (1, 1)] {
            flaky_session!(flaky, driver, vad, s);
            let turn = s
                .begin_task("send Sam the notes", TaskScope::MayCommit)
                .unwrap();
            s.on_model_event(turn, burst("b1", send_plan())).unwrap();
            flaky.fail_ui.store(true, Ordering::Relaxed);
            assert!(matches!(
                s.privacy_changed(generation),
                Err(SessionError::Aborted(_))
            ));
            let older = (current != 1).then_some(1);
            if let Some(older) = older {
                assert_eq!(s.submit_frame(frame(1, older)), Err(SessionError::Stale));
            }
            assert_eq!(s.submit_frame(frame(2, current)), Ok(()));
        }
    }

    #[test]
    fn a_failed_ink_is_reported_and_the_task_continues() {
        flaky_session!(flaky, driver, vad, s);
        let turn = s.begin_task("draft a reply", TaskScope::DraftOnly).unwrap();
        flaky.fail_ink.store(true, Ordering::Relaxed);
        assert!(matches!(
            s.on_model_event(turn, ink()),
            Err(SessionError::Ink(_))
        ));
        assert_eq!(s.current_turn(), Some(turn));
    }

    #[test]
    fn recall_is_refused_visibly_and_chatter_is_ignored() {
        session!(mock, driver, vad, s);
        let turn = s.begin_task("draft", TaskScope::MayCommit).unwrap();
        let recall = ModelOutputEvent::RecallKeyframe { frame_id: 1 };
        assert_eq!(
            s.on_model_event(turn, recall),
            Err(SessionError::Unsupported)
        );
        let chatter = ModelOutputEvent::NoOpChatterIgnored;
        assert_eq!(s.on_model_event(turn, chatter), Ok(None));
        assert_eq!(s.current_turn(), Some(turn));
    }

    #[test]
    fn events_from_no_task_an_earlier_turn_or_another_session_are_dropped() {
        session!(mock, driver, vad, s);
        let mut other_driver = ScopedDriver::new(&mock);
        let mut other = Session::new(&mut other_driver, &vad, 1);
        let foreign = other.begin_task("draft", TaskScope::MayCommit).unwrap();
        let move_ = || burst("b1", vec![ActionStep::Move { to: COMPOSE }]);
        assert_eq!(s.on_model_event(foreign, ink()), Err(SessionError::Stale));
        let old = s.begin_task("draft", TaskScope::MayCommit).unwrap();
        let new = s
            .begin_task("draft it shorter", TaskScope::MayCommit)
            .unwrap();
        assert_ne!(old, new);
        for turn in [old, foreign] {
            assert_eq!(s.on_model_event(turn, move_()), Err(SessionError::Stale));
            assert_eq!(s.on_model_event(turn, ink()), Err(SessionError::Stale));
        }
        assert!(injected(&mock).is_empty());
        assert!(mock.ink_commands.lock().unwrap().is_empty());
        assert!(
            s.on_model_event(new, move_())
                .unwrap()
                .unwrap()
                .aborted
                .is_none()
        );
    }
}
