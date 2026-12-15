//! Speech, interruption and pointer-dwell timeline on the host's monotonic millisecond clock:
//! 512-point FFT frame features, a four-frame VAD gate and a deictic dwell binder.
//! (Live CoreAudio capture belongs to the native host.)

mod features;

pub use features::{FRAME_MS, FRAME_SAMPLES, FrameFeatures, SAMPLE_RATE_HZ};

use fd_protocol::geometry::LogicalPoint;
use std::collections::VecDeque;
use std::sync::atomic::{AtomicBool, Ordering};

const GATE_FRAMES: u8 = 4;
// Noise floor = 10th percentile of the last 1.5 s. Pauses between words reach it; steady
// video audio and the rare shared gap in multi-talker babble do not (a plain minimum would).
const NOISE_FLOOR_FRAMES: usize = 75;
// While the gate is open the talker's own voice would drag the floor up and cut a long command
// short, so the floor freezes; a source that holds the gate open past 8 s is not a command.
const MAX_FROZEN_FRAMES: u32 = 400;
// 300 ms of non-speech ends an utterance; shorter gaps are pauses between syllables or words.
const HANGOVER_FRAMES: u32 = 15;
// Two dwells this close in time to the deictic word are a coin toss, so neither binds.
const AMBIGUOUS_DWELL_MS: u64 = 60;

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
    frozen_frames: u32,
}

impl Default for VadPersistenceGate {
    fn default() -> Self {
        Self {
            consecutive_speech_frames: 0,
            required_frames: GATE_FRAMES,
            speech_threshold_dbfs: -50.0,
            recent_levels_dbfs: VecDeque::with_capacity(NOISE_FLOOR_FRAMES),
            frozen_frames: 0,
        }
    }
}

impl VadPersistenceGate {
    pub fn set_ambient_noise_floor(&mut self, ambient_dbfs: f32) {
        self.speech_threshold_dbfs = (ambient_dbfs + 12.0).clamp(-55.0, -25.0);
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
        let open = self.consecutive_speech_frames >= self.required_frames;
        self.frozen_frames = if open { self.frozen_frames + 1 } else { 0 };
        if self.frozen_frames == 0 || self.frozen_frames > MAX_FROZEN_FRAMES {
            if self.recent_levels_dbfs.len() == NOISE_FLOOR_FRAMES {
                self.recent_levels_dbfs.pop_front();
            }
            self.recent_levels_dbfs.push_back(features.rms_dbfs);
            let mut levels: Vec<f32> = self.recent_levels_dbfs.iter().copied().collect();
            levels.sort_by(f32::total_cmp);
            self.set_ambient_noise_floor(levels[levels.len() / 10]);
        }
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
/// Requires an actual contiguous dwell (`>= 60 ms`, inter-sample gap `<= 40 ms`, span `<= 12 pt`);
/// never accepts a single sparse sample or invents an interpolated midpoint.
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
    ) -> Option<LogicalPoint> {
        let utterance_pts: Vec<CursorSample> = self
            .samples
            .iter()
            .copied()
            .filter(|s| s.time_ms >= utterance_start_ms && s.time_ms <= utterance_end_ms)
            .collect();

        if has_contiguous_dwell(&utterance_pts, 6.0, 60, 40) {
            return utterance_pts.last().map(|s| s.point);
        }

        let win_start = word_start_ms.saturating_sub(250);
        let win_end = word_start_ms + 50;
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
                if bounding_span(&cluster).unwrap_or(f64::MAX) > 12.0 {
                    cluster.pop();
                    break;
                }
            }
            let duration = cluster.last().unwrap().time_ms - cluster.first().unwrap().time_ms;
            if cluster.len() >= 2 && duration >= 60 {
                let mid_time =
                    (cluster.first().unwrap().time_ms + cluster.last().unwrap().time_ms) / 2;
                let dist_ms = mid_time.abs_diff(word_start_ms);
                if dist_ms <= 120 {
                    dwells.push((dist_ms, cluster.last().unwrap().point));
                }
            }
        }
        let &(best_dist, best) = dwells.iter().min_by_key(|(dist, _)| *dist)?;
        let rival = dwells.iter().any(|&(dist, p)| {
            dist <= best_dist + AMBIGUOUS_DWELL_MS && (p.x - best.x).hypot(p.y - best.y) > 12.0
        });
        (!rival).then_some(best)
    }
}

/// What speech can tell the host. Voice may interrupt; it has no way to approve.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum SpeechEvent {
    /// Start of the first of the four gated frames.
    Onset { time_ms: u64 },
    /// End of the last gated frame, reported after the hangover.
    Ended { time_ms: u64 },
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum TimelineError {
    /// The user spoke again after this command's utterance ended.
    StaleCommand,
    /// No recorded dwell, or dwells on two targets; never guess a point.
    NoUnambiguousDwell,
    UtteranceInProgress,
}

/// Binds PCM frames, cursor samples and commands on one host clock (ms).
///
/// Every speech onset sets `cancel`, the same flag `BurstExecutor` polls before each step.
/// The flag stays latched until the host calls `clear_interruption` after the utterance ends,
/// so a slow step cannot miss a short "stop". Commands derived from earlier utterances are
/// rejected by `ensure_fresh` once a newer utterance has begun.
pub struct SpeechTimeline<'a> {
    gate: VadPersistenceGate,
    pointer: DeicticPointerTimeline,
    cancel: &'a AtomicBool,
    speaking: bool,
    frames_since_speech: u32,
    last_speech_end_ms: u64,
    last_onset_ms: Option<u64>,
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
        }
    }

    pub fn push_pcm_frame(
        &mut self,
        start_ms: u64,
        frame: &[f32; FRAME_SAMPLES],
    ) -> Option<SpeechEvent> {
        if self.gate.push_features(&FrameFeatures::extract(frame)) {
            self.frames_since_speech = 0;
            self.last_speech_end_ms = start_ms + FRAME_MS;
            if !self.speaking {
                self.speaking = true;
                let onset = start_ms.saturating_sub(FRAME_MS * u64::from(GATE_FRAMES - 1));
                self.last_onset_ms = Some(onset);
                self.cancel.store(true, Ordering::Release);
                return Some(SpeechEvent::Onset { time_ms: onset });
            }
        } else if self.speaking {
            self.frames_since_speech += 1;
            if self.frames_since_speech >= HANGOVER_FRAMES {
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
            .ok_or(TimelineError::NoUnambiguousDwell)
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
        assert_eq!(tl.resolve_deictic_point(950, 1000, 1050), None);
    }

    #[test]
    fn deictic_dwell_binds_pause_before_cursor_moves_away() {
        let mut tl = DeicticPointerTimeline::default();
        for t in (900..=990).step_by(20) {
            tl.push_sample(t, LogicalPoint::new(300.0, 400.0));
        }
        tl.push_sample(1040, LogicalPoint::new(500.0, 650.0));
        tl.push_sample(1100, LogicalPoint::new(720.0, 800.0));

        let bound = tl.resolve_deictic_point(850, 1000, 1120);
        assert_eq!(bound, Some(LogicalPoint::new(300.0, 400.0)));
    }

    #[test]
    fn near_simultaneous_dwells_on_two_targets_bind_neither() {
        let mut tl = DeicticPointerTimeline::default();
        // A hop between adjacent targets while saying "here": dwell midpoints 70 ms and 10 ms away.
        for t in (900..=960).step_by(20) {
            tl.push_sample(t, LogicalPoint::new(300.0, 400.0));
        }
        for t in (980..=1040).step_by(20) {
            tl.push_sample(t, LogicalPoint::new(340.0, 400.0));
        }
        assert_eq!(tl.resolve_deictic_point(850, 1000, 1100), None);
    }
}
