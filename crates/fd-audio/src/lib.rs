//! Speech, interruption and pointer-dwell timeline on the host's monotonic millisecond clock:
//! 512-point FFT frame features, a four-frame VAD gate and a deictic dwell binder.
//! (Live CoreAudio capture belongs to the native host.)
//!
//! # Host contract
//!
//! - **One capture-time clock.** PCM frame starts and cursor sample times come from the same
//!   monotonic millisecond clock, stamped when the audio was captured or the cursor was read,
//!   not when the host delivered them. Any skew between the two moves the bound point by the
//!   same amount. The clock must never step back, and each stream is pushed in capture order
//!   (merge event-tap and polled cursor samples before pushing). The host polls the cursor at
//!   least every 40 ms (20 ms planned); a longer gap in a word's window makes its bind abstain.
//!   Checked on arrival:
//!   - a cursor sample not newer than the newest one is dropped, so a late sample can never
//!     change a bind that history already decided;
//!   - a PCM frame is in order when it starts within 10 ms of the previous frame's end, so stamp
//!     jitter must stay within ±5 ms. One starting later marks dropped audio. One starting
//!     earlier is dropped: a copy of the previous frame silently; anything older (out of order,
//!     or a clock step back) also holds the cancel flag until frames are in order again,
//!     because voice cannot interrupt meanwhile, and returns
//!     [`SpeechEvent::AudioOutOfOrder`].
//!
//!   After a clock step back the cancel flag therefore stays set, and cursor samples are dropped,
//!   until the clock passes the last accepted time. To recover sooner, for example after one
//!   frame stamped far ahead, the host drops the timeline and creates a new one on the same
//!   cancel flag, then clears it.
//! - **Physical cursor motion only.** Moves the executor injects (tagged synthetic, see
//!   `fd_safety::SyntheticInputLedger`) are never pushed as cursor samples, otherwise the
//!   agent's own pointer would answer "here".
//! - **Onset and unheard audio cancel the pending approval.** On every [`SpeechEvent::Onset`]
//!   and every [`SpeechEvent::AudioOutOfOrder`], the host calls
//!   `BurstExecutor::cancel_confirmation` before it retries, clears the interruption or
//!   recreates the timeline. Speech in out-of-order audio is never heard, so it raises no
//!   `Onset`; without this a correction could leave an earlier approval usable.
//! - **Clearing is not resuming.** [`SpeechTimeline::clear_interruption`] only lowers the cancel
//!   flag once the utterance has ended, so later bursts may run. It never restarts the burst
//!   speech aborted: the executor does not replay the rest of a burst, and continuing a paused
//!   task takes a new, explicit instruction from the user that produces a new burst.

mod features;

pub use features::{FRAME_MS, FRAME_SAMPLES, FrameFeatures, SAMPLE_RATE_HZ};

use fd_protocol::geometry::LogicalPoint;
use std::collections::VecDeque;
use std::sync::atomic::{AtomicBool, Ordering};

const GATE_FRAMES: u8 = 4;
// Noise floor = 10th percentile of the last 1.5 s, updated every frame. Pauses between words
// reach it, so a command never raises its own floor; steady video audio and the rare shared gap
// in multi-talker babble do not (a plain minimum would). A sustained source with no dips fills
// 68 of the 75 frames after ~1.36 s, its frames then fail the threshold and the 300 ms
// hangover ends the utterance: the gate releases within ~1.7 s of onset at any level. The same
// holds for a single vowel held that long, which this gate cannot tell from a steady tone.
const NOISE_FLOOR_FRAMES: usize = 75;
// 300 ms of non-speech ends an utterance; shorter gaps are pauses between syllables or words.
const HANGOVER_FRAMES: u32 = 15;
// Two dwells this close in time to the deictic word are a coin toss, so neither binds.
const AMBIGUOUS_DWELL_MS: u64 = 60;
// A word-time dwell stays within 2.5 pt for 60 ms: a glide at 42 pt/s or faster moves farther.
const DWELL_SPAN_PT: f64 = 2.5;

/// 4-frame (`80 ms` @ 20 ms/frame) persistence gate over extracted acoustic features.
///
/// Why 4 frames (not 3): an unaligned `40 ms` mechanical keyboard/mouse transient can straddle
/// three adjacent `20 ms` frame windows (`[0..20]`, `[20..40]`, `[40..60]`), so 4 consecutive
/// active frames (`> 60 ms` guaranteed continuous span) plus an adaptive speech threshold above
/// ambient noise floor (`-50 dBFS` default, updated via `set_ambient_noise_floor`) prevents false aborts.
pub struct VadPersistenceGate {
    consecutive_speech_frames: u8,
    required_frames: u8,
    speech_threshold_dbfs: f32,
    recent_levels_dbfs: VecDeque<f32>,
}

impl Default for VadPersistenceGate {
    fn default() -> Self {
        Self {
            consecutive_speech_frames: 0,
            required_frames: GATE_FRAMES,
            speech_threshold_dbfs: -50.0,
            recent_levels_dbfs: VecDeque::with_capacity(NOISE_FLOOR_FRAMES),
        }
    }
}

impl VadPersistenceGate {
    /// Speech must be 12 dB above ambient. No upper cap: a capped threshold lets a loud steady
    /// source hold the gate (and the cancel flag) open forever.
    pub fn set_ambient_noise_floor(&mut self, ambient_dbfs: f32) {
        self.speech_threshold_dbfs = (ambient_dbfs + 12.0).max(-55.0);
    }

    pub fn process_frame(
        &mut self,
        rms_dbfs: f32,
        formant_dominates_rumble: bool,
        is_tonal_speech: bool,
    ) -> bool {
        if rms_dbfs > self.speech_threshold_dbfs && formant_dominates_rumble && is_tonal_speech {
            self.consecutive_speech_frames = self.consecutive_speech_frames.saturating_add(1);
        } else {
            self.consecutive_speech_frames = 0;
        }
        self.consecutive_speech_frames >= self.required_frames
    }

    /// Adapts the threshold to the recent noise floor, then gates the frame.
    pub fn push_features(&mut self, features: &FrameFeatures) -> bool {
        if self.recent_levels_dbfs.len() == NOISE_FLOOR_FRAMES {
            self.recent_levels_dbfs.pop_front();
        }
        self.recent_levels_dbfs.push_back(features.rms_dbfs);
        let mut levels: Vec<f32> = self.recent_levels_dbfs.iter().copied().collect();
        levels.sort_by(f32::total_cmp);
        self.set_ambient_noise_floor(levels[levels.len() / 10]);
        self.process_frame(
            features.rms_dbfs,
            features.formant_dominates_rumble,
            features.is_tonal_speech,
        )
    }
}

#[derive(Debug, Clone, Copy)]
pub struct CursorSample {
    pub time_ms: u64,
    pub point: LogicalPoint,
}

/// Aligns deictic speech ("click *right here*") with monotonic cursor history.
/// Requires an actual contiguous dwell (`>= 60 ms`, inter-sample gap `<= 40 ms`, span `<= 2.5 pt`);
/// never accepts a single sparse sample, a slow glide or an interpolated midpoint. Dwells more
/// than 12 pt apart are different targets. Sample times must strictly increase (see the host
/// contract). History is kept for 5 s. A bind's evidence window is the utterance plus 250 ms
/// before to 110 ms after the word. Until a sample at or past its end arrives the bind is
/// pending; from then on the answer for a command is fixed until the window's start ages out,
/// after which it abstains for good. A word window with a gap over 40 ms between samples,
/// including before the first one, abstains too.
pub struct DeicticPointerTimeline {
    samples: VecDeque<CursorSample>,
    retention_ms: u64,
}

impl Default for DeicticPointerTimeline {
    fn default() -> Self {
        Self {
            samples: VecDeque::with_capacity(512),
            retention_ms: 5_000,
        }
    }
}

impl DeicticPointerTimeline {
    pub fn push_sample(&mut self, time_ms: u64, point: LogicalPoint) {
        if self
            .samples
            .back()
            .is_some_and(|last| time_ms <= last.time_ms)
        {
            return;
        }
        while let Some(front) = self.samples.front() {
            if time_ms.saturating_sub(front.time_ms) > self.retention_ms {
                self.samples.pop_front();
            } else {
                break;
            }
        }
        self.samples.push_back(CursorSample { time_ms, point });
    }

    pub fn resolve_deictic_point(
        &self,
        utterance_start_ms: u64,
        word_start_ms: u64,
        utterance_end_ms: u64,
    ) -> Result<LogicalPoint, TimelineError> {
        // A dwell starting up to 50 ms after the word gets its full 60 ms to compete, so an
        // arrival at onset is weighed against the dwell it left instead of losing by truncation.
        let win_start = word_start_ms.saturating_sub(250);
        let win_end = word_start_ms.saturating_add(50 + 60);

        // Retained history is [newest - retention, newest]. Evidence that aged out may have held
        // a rival dwell: abstain for good. Evidence not yet recorded is only pending.
        let newest = self.samples.back().map(|s| s.time_ms);
        if newest.is_some_and(|n| {
            utterance_start_ms.min(win_start) < n.saturating_sub(self.retention_ms)
        }) {
            return Err(TimelineError::NoUnambiguousDwell);
        }
        if newest.is_none_or(|n| utterance_end_ms.max(win_end) > n) {
            return Err(TimelineError::CursorHistoryPending);
        }

        let utterance_pts: Vec<CursorSample> = self
            .samples
            .iter()
            .copied()
            .filter(|s| s.time_ms >= utterance_start_ms && s.time_ms <= utterance_end_ms)
            .collect();

        // Only a cursor recorded still from start to end binds without looking at the word.
        let covered = utterance_pts
            .first()
            .is_some_and(|s| s.time_ms <= utterance_start_ms.saturating_add(40))
            && utterance_pts
                .last()
                .is_some_and(|s| s.time_ms.saturating_add(40) >= utterance_end_ms);
        if covered && has_contiguous_dwell(&utterance_pts, 6.0, 60, 40) {
            return Ok(utterance_pts.last().unwrap().point);
        }

        // A hole hides a rival dwell as well as eviction does: a stalled poller or a fresh
        // timeline. Every 40 ms of the word window must hold a sample.
        let mut prev = win_start;
        for s in self.samples.iter().skip_while(|s| s.time_ms < win_start) {
            if s.time_ms.saturating_sub(prev) > 40 {
                return Err(TimelineError::NoUnambiguousDwell);
            }
            if s.time_ms >= win_end {
                break;
            }
            prev = s.time_ms;
        }

        let candidates: Vec<CursorSample> = self
            .samples
            .iter()
            .copied()
            .filter(|s| s.time_ms >= win_start && s.time_ms <= win_end)
            .collect();

        let mut dwells: Vec<(u64, LogicalPoint)> = Vec::new();
        for i in 0..candidates.len() {
            let mut cluster = vec![candidates[i]];
            for next in candidates.iter().skip(i + 1) {
                if next.time_ms.saturating_sub(cluster.last().unwrap().time_ms) > 40 {
                    break;
                }
                cluster.push(*next);
                if bounding_span(&cluster).unwrap_or(f64::MAX) > DWELL_SPAN_PT {
                    cluster.pop();
                    break;
                }
            }
            let (first, last) = (
                cluster.first().unwrap().time_ms,
                cluster.last().unwrap().time_ms,
            );
            if cluster.len() >= 2 && last.saturating_sub(first) >= 60 {
                let mid_time = first.midpoint(last);
                let dist_ms = mid_time.abs_diff(word_start_ms);
                if dist_ms <= 120 {
                    dwells.push((dist_ms, cluster.last().unwrap().point));
                }
            }
        }
        let &(best_dist, best) = dwells
            .iter()
            .min_by_key(|(dist, _)| *dist)
            .ok_or(TimelineError::NoUnambiguousDwell)?;
        let rival = dwells.iter().any(|&(dist, p)| {
            dist <= best_dist + AMBIGUOUS_DWELL_MS && (p.x - best.x).hypot(p.y - best.y) > 12.0
        });
        if rival {
            return Err(TimelineError::NoUnambiguousDwell);
        }
        Ok(best)
    }
}

/// What speech can tell the host. Voice may interrupt; it has no way to approve.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum SpeechEvent {
    /// Start of the first of the four gated frames.
    Onset { time_ms: u64 },
    /// End of the last gated frame, reported after the hangover.
    Ended { time_ms: u64 },
    /// A frame stamped before audio already accepted was dropped unheard, so any speech in it
    /// is lost. Returned for every such frame; the cancel flag is held.
    AudioOutOfOrder { time_ms: u64 },
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum TimelineError {
    /// The user spoke again after this command's utterance ended.
    StaleCommand,
    /// No recorded dwell, dwells on two targets, or evidence that aged out of retention; never
    /// guess a point. Final for this command: binding it later returns this again. The host asks
    /// the user to clarify.
    NoUnambiguousDwell,
    /// No cursor sample at or past the end of the evidence window yet. Not an answer: bind again
    /// after the next cursor sample.
    CursorHistoryPending,
    UtteranceInProgress,
    /// PCM frames are arriving stamped before audio already accepted, so voice cannot interrupt;
    /// the cancel flag stays set until a frame arrives in order.
    AudioOutOfOrder,
}

/// Binds PCM frames, cursor samples and commands on one host clock (ms).
///
/// Every speech onset sets `cancel`, the same flag `BurstExecutor` polls before each step.
/// The flag stays latched until the host calls `clear_interruption` after the utterance ends,
/// so a slow step cannot miss a short "stop". Commands derived from earlier utterances are
/// rejected by `ensure_fresh` once a newer utterance has begun. See the crate-level host
/// contract for what the host must do on onset and what clearing does not do.
pub struct SpeechTimeline<'a> {
    gate: VadPersistenceGate,
    pointer: DeicticPointerTimeline,
    cancel: &'a AtomicBool,
    speaking: bool,
    frames_since_speech: u32,
    last_speech_end_ms: u64,
    last_onset_ms: Option<u64>,
    next_frame_ms: Option<u64>,
    audio_behind: bool,
}

impl<'a> SpeechTimeline<'a> {
    pub fn new(cancel: &'a AtomicBool) -> Self {
        Self {
            gate: VadPersistenceGate::default(),
            pointer: DeicticPointerTimeline::default(),
            cancel,
            speaking: false,
            frames_since_speech: 0,
            last_speech_end_ms: 0,
            last_onset_ms: None,
            next_frame_ms: None,
            audio_behind: false,
        }
    }

    pub fn push_pcm_frame(
        &mut self,
        start_ms: u64,
        frame: &[f32; FRAME_SAMPLES],
    ) -> Option<SpeechEvent> {
        // An early frame counted again could pass the four-frame gate on 40 ms of audio and
        // would stamp events in the past, so it is dropped. A copy of the previous frame is
        // harmless; anything older leaves voice unable to interrupt, so hold the cancel flag.
        let early_ms = self
            .next_frame_ms
            .map_or(0, |next| next.saturating_sub(start_ms));
        if early_ms > FRAME_MS / 2 {
            if early_ms > FRAME_MS + FRAME_MS / 2 {
                self.audio_behind = true;
                self.cancel.store(true, Ordering::Release);
                return Some(SpeechEvent::AudioOutOfOrder { time_ms: start_ms });
            }
            return None;
        }
        self.audio_behind = false;
        // Dropped audio breaks the run of gated frames and ends any open utterance.
        let gap = self
            .next_frame_ms
            .is_some_and(|next| start_ms > next.saturating_add(FRAME_MS / 2));
        self.next_frame_ms = Some(start_ms.saturating_add(FRAME_MS));
        if gap {
            self.gate.consecutive_speech_frames = 0;
        }
        if self.gate.push_features(&FrameFeatures::extract(frame)) {
            self.frames_since_speech = 0;
            self.last_speech_end_ms = start_ms.saturating_add(FRAME_MS);
            if !self.speaking {
                self.speaking = true;
                let onset = start_ms.saturating_sub(FRAME_MS * u64::from(GATE_FRAMES - 1));
                self.last_onset_ms = Some(onset);
                self.cancel.store(true, Ordering::Release);
                return Some(SpeechEvent::Onset { time_ms: onset });
            }
        } else if self.speaking {
            self.frames_since_speech += 1;
            if gap || self.frames_since_speech >= HANGOVER_FRAMES {
                self.speaking = false;
                return Some(SpeechEvent::Ended {
                    time_ms: self.last_speech_end_ms,
                });
            }
        }
        None
    }

    /// The host also polls a parked cursor periodically; the OS sends no events for it.
    pub fn push_cursor(&mut self, time_ms: u64, point: LogicalPoint) {
        self.pointer.push_sample(time_ms, point);
    }

    pub fn clear_interruption(&self) -> Result<(), TimelineError> {
        if self.speaking {
            return Err(TimelineError::UtteranceInProgress);
        }
        if self.audio_behind {
            return Err(TimelineError::AudioOutOfOrder);
        }
        self.cancel.store(false, Ordering::Release);
        Ok(())
    }

    pub fn ensure_fresh(&self, utterance_end_ms: u64) -> Result<(), TimelineError> {
        if self
            .last_onset_ms
            .is_some_and(|onset| onset > utterance_end_ms)
        {
            return Err(TimelineError::StaleCommand);
        }
        Ok(())
    }

    /// The bound point is always a recorded cursor sample.
    pub fn bind_deictic(
        &self,
        utterance_start_ms: u64,
        word_start_ms: u64,
        utterance_end_ms: u64,
    ) -> Result<LogicalPoint, TimelineError> {
        self.ensure_fresh(utterance_end_ms)?;
        self.pointer
            .resolve_deictic_point(utterance_start_ms, word_start_ms, utterance_end_ms)
    }
}

fn has_contiguous_dwell(
    samples: &[CursorSample],
    max_span_pt: f64,
    min_duration_ms: u64,
    max_gap_ms: u64,
) -> bool {
    if samples.len() < 2 {
        return false;
    }
    let duration = samples
        .last()
        .unwrap()
        .time_ms
        .saturating_sub(samples.first().unwrap().time_ms);
    if duration < min_duration_ms {
        return false;
    }
    if samples
        .windows(2)
        .any(|w| w[1].time_ms.saturating_sub(w[0].time_ms) > max_gap_ms)
    {
        return false;
    }
    bounding_span(samples).is_some_and(|span| span <= max_span_pt)
}

fn bounding_span(samples: &[CursorSample]) -> Option<f64> {
    let first = samples.first()?;
    let (mut min_x, mut max_x) = (first.point.x, first.point.x);
    let (mut min_y, mut max_y) = (first.point.y, first.point.y);
    for s in samples.iter().skip(1) {
        min_x = min_x.min(s.point.x);
        max_x = max_x.max(s.point.x);
        min_y = min_y.min(s.point.y);
        max_y = max_y.max(s.point.y);
    }
    Some(((max_x - min_x).powi(2) + (max_y - min_y).powi(2)).sqrt())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn unaligned_40ms_key_click_spanning_three_frames_does_not_trigger_vad() {
        let mut vad = VadPersistenceGate::default();
        assert!(!vad.process_frame(-32.0, true, true));
        assert!(!vad.process_frame(-34.0, true, true));
        assert!(!vad.process_frame(-36.0, true, true)); // 3 straddled frames still rejected
        assert!(!vad.process_frame(-58.0, false, false));

        // 4 consecutive speech frames above adaptive floor trigger speech onset.
        assert!(!vad.process_frame(-28.0, true, true));
        assert!(!vad.process_frame(-28.0, true, true));
        assert!(!vad.process_frame(-28.0, true, true));
        assert!(vad.process_frame(-28.0, true, true));
    }

    #[test]
    fn single_sparse_sample_cannot_bypass_dwell_requirement() {
        let mut tl = DeicticPointerTimeline::default();
        tl.push_sample(1000, LogicalPoint::new(300.0, 400.0));
        // A later poll elsewhere completes the history.
        tl.push_sample(1200, LogicalPoint::new(720.0, 800.0));
        assert_eq!(
            tl.resolve_deictic_point(950, 1000, 1050),
            Err(TimelineError::NoUnambiguousDwell)
        );
    }

    #[test]
    fn deictic_dwell_binds_pause_before_cursor_moves_away() {
        let mut tl = DeicticPointerTimeline::default();
        for t in (760..=980).step_by(20) {
            tl.push_sample(t, LogicalPoint::new(300.0, 400.0));
        }
        // Then it moves away 50 pt per 20 ms poll, through the end of the history.
        for (i, t) in (1000..=1120).step_by(20).enumerate() {
            tl.push_sample(t, LogicalPoint::new(350.0 + 50.0 * i as f64, 400.0));
        }

        let bound = tl.resolve_deictic_point(850, 1000, 1120);
        assert_eq!(bound, Ok(LogicalPoint::new(300.0, 400.0)));
    }

    #[test]
    fn near_simultaneous_dwells_on_two_targets_bind_neither() {
        let mut tl = DeicticPointerTimeline::default();
        // A hop between adjacent targets while saying "here": dwell midpoints 70 ms and 10 ms away.
        for t in (760..=960).step_by(20) {
            tl.push_sample(t, LogicalPoint::new(300.0, 400.0));
        }
        // Polled from the word window's start (750 ms) until past the word window's end at 1110 ms, so the history is complete.
        for t in (980..=1120).step_by(20) {
            tl.push_sample(t, LogicalPoint::new(340.0, 400.0));
        }
        assert_eq!(
            tl.resolve_deictic_point(850, 1000, 1100),
            Err(TimelineError::NoUnambiguousDwell)
        );
    }
}
