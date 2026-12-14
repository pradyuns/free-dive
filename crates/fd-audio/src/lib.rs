//! Zero-weight Acoustic VAD persistence gate & Deictic Audio-Pointer Dwell Binder.

use fd_protocol::geometry::LogicalPoint;
use std::collections::VecDeque;

/// 3-frame (`60 ms` @ 20 ms/frame) persistence VAD filter rejecting `-65 dBFS` silence
/// and `20-40 ms` mechanical keyboard/mouse transient clicks.
pub struct VadPersistenceGate {
    consecutive_speech_frames: u8,
    required_frames: u8,
    silence_floor_dbfs: f32,
}

impl Default for VadPersistenceGate {
    fn default() -> Self {
        Self {
            consecutive_speech_frames: 0,
            required_frames: 3, // 60 ms @ 20 ms frames
            silence_floor_dbfs: -65.0,
        }
    }
}

impl VadPersistenceGate {
    pub fn process_frame(
        &mut self,
        rms_dbfs: f32,
        formant_dominates_rumble: bool,
        is_tonal_speech: bool,
    ) -> bool {
        if rms_dbfs > self.silence_floor_dbfs && formant_dominates_rumble && is_tonal_speech {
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
/// Never invents an interpolated midpoint between moving cursor positions.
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

    /// Resolves a deictic word window (`[word_start_ms - 250, word_start_ms + 50]`)
    /// to an intentional cursor dwell (`span <= 12 pt`, `duration >= 60 ms`, `gap <= 40 ms`).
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

        if let Some(span) = bounding_span(&utterance_pts)
            && span <= 6.0
        {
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
            if duration >= 60 {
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
    fn mechanical_key_click_under_60ms_does_not_trigger_vad() {
        let mut vad = VadPersistenceGate::default();
        assert!(!vad.process_frame(-32.0, true, true));
        assert!(!vad.process_frame(-35.0, true, true));
        assert!(!vad.process_frame(-70.0, false, false)); // 40ms transient ended
        assert!(!vad.process_frame(-30.0, true, true));
        assert!(!vad.process_frame(-30.0, true, true));
        assert!(vad.process_frame(-30.0, true, true)); // 60ms sustained speech triggers
    }

    #[test]
    fn deictic_dwell_binds_pause_before_cursor_moves_away() {
        let mut tl = DeicticPointerTimeline::default();
        // User pauses at (300, 400) around word_start=1000ms, then sweeps cursor away at 1060ms.
        for t in (900..=990).step_by(20) {
            tl.push_sample(t, LogicalPoint::new(300.0, 400.0));
        }
        tl.push_sample(1040, LogicalPoint::new(500.0, 650.0));
        tl.push_sample(1100, LogicalPoint::new(720.0, 800.0));

        let bound = tl.resolve_deictic_point(850, 1000, 1120);
        assert_eq!(bound, Some(LogicalPoint::new(300.0, 400.0)));
    }
}
