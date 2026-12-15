//! 512-point FFT features for one 20 ms PCM frame (16 kHz mono `f32` in `[-1, 1]`).
//! shortcut: the PCM format is assumed until CHA-12 fixes the Swift–Rust contract.

use std::f32::consts::{PI, TAU};

pub const SAMPLE_RATE_HZ: f32 = 16_000.0;
pub const FRAME_MS: u64 = 20;
pub const FRAME_SAMPLES: usize = 320;
const FFT_SIZE: usize = 512;

const HZ_PER_BIN: f32 = SAMPLE_RATE_HZ / FFT_SIZE as f32;
const SILENCE_DBFS: f32 = -120.0;
// White noise measures ~0.56; voiced speech harmonics sit far below.
const MAX_TONAL_FLATNESS: f32 = 0.3;

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct FrameFeatures {
    pub rms_dbfs: f32,
    /// 300–3400 Hz energy exceeds 20–300 Hz energy (HVAC, desk thumps, mains hum).
    pub formant_dominates_rumble: bool,
    /// Low spectral flatness in the formant band: harmonics, not broadband clicks or hiss.
    pub is_tonal_speech: bool,
}

impl FrameFeatures {
    pub fn extract(frame: &[f32; FRAME_SAMPLES]) -> Self {
        let mean_square = frame.iter().map(|s| s * s).sum::<f32>() / FRAME_SAMPLES as f32;
        let rms_dbfs = (10.0 * mean_square.log10()).max(SILENCE_DBFS);

        // Hann window, zero-padded from 320 to 512 samples.
        let mut re = [0.0; FFT_SIZE];
        for (n, (out, s)) in re.iter_mut().zip(frame).enumerate() {
            *out = s * (0.5 - 0.5 * (TAU * n as f32 / (FRAME_SAMPLES - 1) as f32).cos());
        }
        let mut im = [0.0; FFT_SIZE];
        fft(&mut re, &mut im);
        let power = |k: usize| re[k] * re[k] + im[k] * im[k];
        let band = |lo_hz: f32, hi_hz: f32| {
            (lo_hz / HZ_PER_BIN).ceil() as usize..=(hi_hz / HZ_PER_BIN).floor() as usize
        };

        let rumble: f32 = band(20.0, 299.0).map(power).sum();
        let formant_bins = band(300.0, 3400.0);
        let formant: f32 = formant_bins.clone().map(power).sum();
        let bins = formant_bins.clone().count() as f32;
        let log_mean = formant_bins.map(|k| (power(k) + 1e-12).ln()).sum::<f32>() / bins;
        let flatness = log_mean.exp() / (formant / bins + 1e-12);

        Self {
            rms_dbfs,
            formant_dominates_rumble: formant > rumble,
            is_tonal_speech: flatness < MAX_TONAL_FLATNESS,
        }
    }
}

/// In-place iterative radix-2 decimation-in-time FFT.
fn fft(re: &mut [f32; FFT_SIZE], im: &mut [f32; FFT_SIZE]) {
    let bits = FFT_SIZE.trailing_zeros();
    for i in 0..FFT_SIZE {
        let j = i.reverse_bits() >> (usize::BITS - bits);
        if i < j {
            re.swap(i, j);
            im.swap(i, j);
        }
    }
    let mut len = 2;
    while len <= FFT_SIZE {
        let half = len / 2;
        for start in (0..FFT_SIZE).step_by(len) {
            for k in 0..half {
                // Twiddles computed per index rather than by repeated multiplication to avoid drift.
                let (sin, cos) = (-2.0 * PI * k as f32 / len as f32).sin_cos();
                let (a, b) = (start + k, start + k + half);
                let tr = re[b] * cos - im[b] * sin;
                let ti = re[b] * sin + im[b] * cos;
                re[b] = re[a] - tr;
                im[b] = im[a] - ti;
                re[a] += tr;
                im[a] += ti;
            }
        }
        len *= 2;
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::f32::consts::TAU;

    fn tone(freq_hz: f32, amplitude: f32) -> [f32; FRAME_SAMPLES] {
        std::array::from_fn(|n| amplitude * (TAU * freq_hz * n as f32 / SAMPLE_RATE_HZ).sin())
    }

    #[test]
    fn fft_of_impulse_is_flat() {
        let mut re = [0.0; FFT_SIZE];
        let mut im = [0.0; FFT_SIZE];
        re[0] = 1.0;
        fft(&mut re, &mut im);
        for k in 0..FFT_SIZE {
            assert!((re[k] - 1.0).abs() < 1e-5 && im[k].abs() < 1e-5, "bin {k}");
        }
    }

    #[test]
    fn fft_of_bin_centred_cosine_peaks_at_that_bin() {
        let mut re: [f32; FFT_SIZE] =
            std::array::from_fn(|n| (TAU * 40.0 * n as f32 / FFT_SIZE as f32).cos());
        let mut im = [0.0; FFT_SIZE];
        fft(&mut re, &mut im);
        let mag = |k: usize| re[k].hypot(im[k]);
        assert!((mag(40) - FFT_SIZE as f32 / 2.0).abs() < 1e-2);
        assert!((mag(FFT_SIZE - 40) - FFT_SIZE as f32 / 2.0).abs() < 1e-2);
        assert!(
            (0..FFT_SIZE)
                .filter(|&k| k != 40 && k != FFT_SIZE - 40)
                .all(|k| mag(k) < 1e-2)
        );
    }

    #[test]
    fn rms_of_full_scale_sine_is_minus_3_dbfs_and_silence_is_floored() {
        assert!((FrameFeatures::extract(&tone(1000.0, 1.0)).rms_dbfs + 3.01).abs() < 0.05);
        assert_eq!(
            FrameFeatures::extract(&[0.0; FRAME_SAMPLES]).rms_dbfs,
            -120.0
        );
    }

    #[test]
    fn low_rumble_does_not_dominate_formant_band() {
        assert!(!FrameFeatures::extract(&tone(90.0, 0.3)).formant_dominates_rumble);
        assert!(FrameFeatures::extract(&tone(900.0, 0.3)).formant_dominates_rumble);
    }

    #[test]
    fn white_noise_is_not_tonal_but_harmonic_stack_is() {
        let mut seed = 0x2545_f491_u32;
        let noise: [f32; FRAME_SAMPLES] = std::array::from_fn(|_| {
            seed ^= seed << 13;
            seed ^= seed >> 17;
            seed ^= seed << 5;
            seed as f32 / u32::MAX as f32 - 0.5
        });
        assert!(!FrameFeatures::extract(&noise).is_tonal_speech);

        let harmonics: [f32; FRAME_SAMPLES] = std::array::from_fn(|n| {
            (1..=20)
                .map(|h| 0.05 * (TAU * 150.0 * h as f32 * n as f32 / SAMPLE_RATE_HZ).sin())
                .sum()
        });
        assert!(FrameFeatures::extract(&harmonics).is_tonal_speech);
    }
}
