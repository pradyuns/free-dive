//! Persistence gate for extracted VAD frame features & Deictic Audio-Pointer Dwell Binder.
//! (Live CoreAudio capture and spectral feature extraction belong to the native host / Milestone 0-1.)

use fd_protocol::geometry::LogicalPoint;
use std::collections::VecDeque;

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
}

impl Default for VadPersistenceGate {
    fn default() -> Self {
        Self {
            consecutive_speech_frames: 0,
            required_frames: 4,
            speech_threshold_dbfs: -50.0,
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

        let mut best: Option<(u64, LogicalPoint)> = None;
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
                if dist_ms <= 120 && best.is_none_or(|(best_dist, _)| dist_ms < best_dist) {
                    best = Some((dist_ms, cluster.last().unwrap().point));
                }
            }
        }
        best.map(|(_, pt)| pt)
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
}
