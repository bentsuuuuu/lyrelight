//! Glow DSP: FFT, band energy, onset/beat, envelope (FR-GL-03).
//!
//! Primary band is 40–150 Hz. When bass energy is near silence, a mid-band
//! (150–2000 Hz) fallback keeps acoustic tracks pulsing. Attack and release
//! are adjustable.

use std::f32::consts::PI;
use std::sync::Arc;

use rustfft::num_complex::Complex;
use rustfft::{Fft, FftPlanner};

use crate::ring::SpscRingBuffer;

#[derive(Clone, Copy, Debug)]
pub struct DspConfig {
    pub sample_rate: u32,
    pub window_size: u32,
    pub fft_size: u32,
    pub hop_size: u32,
    pub bass_low_hz: f32,
    pub bass_high_hz: f32,
    pub mid_low_hz: f32,
    pub mid_high_hz: f32,
    pub flux_window_frames: u32,
    pub threshold_multiplier: f32,
    pub threshold_offset: f32,
    pub log_compression: f32,
    pub min_beat_interval_ms: f32,
    pub attack_ms: f32,
    pub release_ms: f32,
    pub silence_db: f32,
}

impl DspConfig {
    pub fn default_for_sample_rate(sample_rate: u32) -> Self {
        let sr = if sample_rate == 0 { 48_000 } else { sample_rate };
        let (window_size, fft_size, hop_size) = if sr >= 88_200 {
            (2048, 4096, 512)
        } else {
            (1024, 2048, 256)
        };
        let hop_rate = sr as f32 / hop_size as f32;
        Self {
            sample_rate: sr,
            window_size,
            fft_size,
            hop_size,
            bass_low_hz: 40.0,
            bass_high_hz: 150.0,
            mid_low_hz: 150.0,
            mid_high_hz: 2000.0,
            flux_window_frames: (hop_rate * 0.75).round().max(16.0) as u32,
            threshold_multiplier: 2.1,
            threshold_offset: 0.05,
            log_compression: 4.0,
            min_beat_interval_ms: 250.0,
            attack_ms: 5.0,
            release_ms: 160.0,
            silence_db: -60.0,
        }
    }
}

#[derive(Clone, Copy, Debug, Default)]
pub struct DspFrame {
    pub envelope: f32,
    pub bass_energy: f32,
    pub mid_energy: f32,
    pub loudness: f32,
    pub spectral_flux: f32,
    pub adaptive_threshold: f32,
    pub rms_db: f32,
    pub beat_detected: bool,
    pub is_silent: bool,
    pub used_mid_fallback: bool,
    pub frame_index: u64,
}

pub struct DspEngine {
    config: DspConfig,
    window_size: usize,
    fft_size: usize,
    hop_size: usize,
    sample_ring: Box<[f32]>,
    sample_write_idx: usize,
    samples_since_hop: usize,
    window: Box<[f32]>,
    window_coherent_gain: f32,
    fft_plan: Arc<dyn Fft<f32>>,
    fft_buf: Box<[Complex<f32>]>,
    fft_scratch: Box<[Complex<f32>]>,
    bass_bin_start: usize,
    bass_bin_end: usize,
    mid_bin_start: usize,
    mid_bin_end: usize,
    prev_bass_log_mag: Box<[f32]>,
    prev_mid_log_mag: Box<[f32]>,
    has_prev_spectrum: bool,
    flux_history: Box<[f32]>,
    flux_hist_idx: usize,
    flux_hist_count: usize,
    flux_hist_sum: f64,
    recent_peak_flux: f32,
    peak_decay_coeff: f32,
    flux_prev2: f32,
    flux_prev1: f32,
    thresh_prev1: f32,
    last_beat_flux: f32,
    frames_since_beat: u32,
    min_beat_frames: u32,
    override_guard_frames: u32,
    envelope: f32,
    attack_coeff: f32,
    release_coeff: f32,
    silent_frames: u32,
    silence_hold_frames: u32,
    frame_index: u64,
    last_result: DspFrame,
}

impl DspEngine {
    pub fn new(mut config: DspConfig) -> Self {
        if config.sample_rate == 0 {
            config.sample_rate = 48_000;
        }
        let window_size = (config.window_size as usize).max(128).next_power_of_two();
        let fft_size = (config.fft_size as usize)
            .max(window_size)
            .next_power_of_two();
        let hop_size = (config.hop_size as usize).clamp(32, window_size);
        let flux_win = (config.flux_window_frames as usize).max(8);
        config.window_size = window_size as u32;
        config.fft_size = fft_size as u32;
        config.hop_size = hop_size as u32;
        config.flux_window_frames = flux_win as u32;

        let mut window_vec = Vec::with_capacity(window_size);
        let mut win_sum = 0.0f32;
        for i in 0..window_size {
            let w = 0.5 * (1.0 - (2.0 * PI * i as f32 / (window_size - 1) as f32).cos());
            window_vec.push(w);
            win_sum += w;
        }
        let window_coherent_gain = (win_sum * 0.5).max(1.0);

        let mut planner = FftPlanner::<f32>::new();
        let fft_plan = planner.plan_fft_forward(fft_size);
        let scratch_len = fft_plan.get_inplace_scratch_len();

        let (bass_bin_start, bass_bin_end) =
            bin_range(config.sample_rate, fft_size, config.bass_low_hz, config.bass_high_hz);
        let (mid_bin_start, mid_bin_end) =
            bin_range(config.sample_rate, fft_size, config.mid_low_hz, config.mid_high_hz);
        let bass_bins = bass_bin_end - bass_bin_start + 1;
        let mid_bins = mid_bin_end - mid_bin_start + 1;

        let hop_dt_ms = (hop_size as f32 / config.sample_rate as f32) * 1000.0;
        let min_beat_frames = (config.min_beat_interval_ms / hop_dt_ms).round().max(1.0) as u32;
        let override_guard_frames = (110.0 / hop_dt_ms).round().max(1.0) as u32;
        let attack_coeff = envelope_coeff(config.attack_ms, hop_dt_ms);
        let release_coeff = envelope_coeff(config.release_ms, hop_dt_ms);
        let silence_hold_frames = (500.0 / hop_dt_ms).round().max(1.0) as u32;
        let peak_decay_coeff = (-hop_dt_ms / 1400.0).exp();

        Self {
            config,
            window_size,
            fft_size,
            hop_size,
            sample_ring: vec![0.0; window_size].into_boxed_slice(),
            sample_write_idx: 0,
            samples_since_hop: 0,
            window: window_vec.into_boxed_slice(),
            window_coherent_gain,
            fft_plan,
            fft_buf: vec![Complex::new(0.0, 0.0); fft_size].into_boxed_slice(),
            fft_scratch: vec![Complex::new(0.0, 0.0); scratch_len].into_boxed_slice(),
            bass_bin_start,
            bass_bin_end,
            mid_bin_start,
            mid_bin_end,
            prev_bass_log_mag: vec![0.0; bass_bins].into_boxed_slice(),
            prev_mid_log_mag: vec![0.0; mid_bins].into_boxed_slice(),
            has_prev_spectrum: false,
            flux_history: vec![0.0; flux_win].into_boxed_slice(),
            flux_hist_idx: 0,
            flux_hist_count: 0,
            flux_hist_sum: 0.0,
            recent_peak_flux: 0.0,
            peak_decay_coeff,
            flux_prev2: 0.0,
            flux_prev1: 0.0,
            thresh_prev1: 0.0,
            last_beat_flux: 0.0,
            frames_since_beat: min_beat_frames,
            min_beat_frames,
            override_guard_frames,
            envelope: 0.0,
            attack_coeff,
            release_coeff,
            silent_frames: silence_hold_frames,
            silence_hold_frames,
            frame_index: 0,
            last_result: DspFrame {
                is_silent: true,
                rms_db: -120.0,
                ..DspFrame::default()
            },
        }
    }

    pub fn config(&self) -> DspConfig {
        self.config
    }

    pub fn hop_size(&self) -> usize {
        self.hop_size
    }

    pub fn set_attack_release(&mut self, attack_ms: f32, release_ms: f32) {
        self.config.attack_ms = attack_ms.clamp(1.0, 80.0);
        self.config.release_ms = release_ms.clamp(20.0, 800.0);
        let hop_dt_ms = (self.hop_size as f32 / self.config.sample_rate as f32) * 1000.0;
        self.attack_coeff = envelope_coeff(self.config.attack_ms, hop_dt_ms);
        self.release_coeff = envelope_coeff(self.config.release_ms, hop_dt_ms);
    }

    pub fn reset(&mut self) {
        self.sample_ring.fill(0.0);
        self.sample_write_idx = 0;
        self.samples_since_hop = 0;
        self.prev_bass_log_mag.fill(0.0);
        self.prev_mid_log_mag.fill(0.0);
        self.has_prev_spectrum = false;
        self.flux_history.fill(0.0);
        self.flux_hist_idx = 0;
        self.flux_hist_count = 0;
        self.flux_hist_sum = 0.0;
        self.recent_peak_flux = 0.0;
        self.flux_prev2 = 0.0;
        self.flux_prev1 = 0.0;
        self.thresh_prev1 = 0.0;
        self.last_beat_flux = 0.0;
        self.frames_since_beat = self.min_beat_frames;
        self.envelope = 0.0;
        self.silent_frames = self.silence_hold_frames;
        self.frame_index = 0;
        self.last_result = DspFrame {
            is_silent: true,
            rms_db: -120.0,
            ..DspFrame::default()
        };
    }

    pub fn push_samples(&mut self, mono_samples: &[f32]) -> (u32, DspFrame) {
        let mut hops = 0u32;
        let mut agg_beat = false;
        let mut agg_env = 0.0f32;
        let win_mask = self.window_size - 1;
        for &s in mono_samples {
            self.sample_ring[self.sample_write_idx] = s;
            self.sample_write_idx = (self.sample_write_idx + 1) & win_mask;
            self.samples_since_hop += 1;
            if self.samples_since_hop >= self.hop_size {
                self.samples_since_hop = 0;
                let res = self.process_hop();
                self.last_result = res;
                agg_beat |= res.beat_detected;
                agg_env = agg_env.max(res.envelope);
                hops += 1;
            }
        }
        let mut out = self.last_result;
        if hops > 0 {
            out.beat_detected = agg_beat;
            out.envelope = agg_env.max(out.envelope);
        }
        (hops, out)
    }

    pub fn drain_ring(&mut self, rb: &SpscRingBuffer) -> (u32, DspFrame, u64) {
        let mut total_hops = 0u32;
        let mut last_host_time_ns = 0u64;
        let mut agg_beat = false;
        let mut agg_env = 0.0f32;
        for _ in 0..8 {
            let mut stack_buf = [0.0f32; 512];
            let (n, ts) = rb.pop_slice(&mut stack_buf);
            if ts != 0 {
                last_host_time_ns = ts;
            }
            if n == 0 {
                break;
            }
            let (hops, frame) = self.push_samples(&stack_buf[..n]);
            total_hops += hops;
            agg_beat |= frame.beat_detected;
            agg_env = agg_env.max(frame.envelope);
            if n < stack_buf.len() {
                break;
            }
        }
        let mut out = self.last_result;
        if total_hops > 0 {
            out.beat_detected = agg_beat;
            out.envelope = agg_env.max(out.envelope);
        }
        (total_hops, out, last_host_time_ns)
    }

    fn process_hop(&mut self) -> DspFrame {
        let win_len = self.window_size;
        let win_mask = win_len - 1;

        let mut hop_sq_sum = 0.0f32;
        let hop_start = self.sample_write_idx.wrapping_sub(self.hop_size) & win_mask;
        for i in 0..self.hop_size {
            let v = self.sample_ring[(hop_start + i) & win_mask];
            hop_sq_sum += v * v;
        }
        let rms = (hop_sq_sum / self.hop_size as f32).sqrt();
        let rms_db = if rms > 1e-6 {
            20.0 * rms.log10()
        } else {
            -120.0
        };
        if rms_db < self.config.silence_db {
            self.silent_frames = self.silent_frames.saturating_add(1);
        } else {
            self.silent_frames = 0;
        }
        let is_silent = self.silent_frames >= self.silence_hold_frames;

        let oldest_idx = self.sample_write_idx;
        for i in 0..win_len {
            let sample = self.sample_ring[(oldest_idx + i) & win_mask];
            self.fft_buf[i] = Complex::new(sample * self.window[i], 0.0);
        }
        for i in win_len..self.fft_size {
            self.fft_buf[i] = Complex::new(0.0, 0.0);
        }
        self.fft_plan
            .process_with_scratch(&mut self.fft_buf, &mut self.fft_scratch);

        let inv_gain = 1.0 / self.window_coherent_gain;
        let gamma = self.config.log_compression.max(0.0);
        let (bass_energy, bass_flux) = band_energy_and_flux(
            &self.fft_buf,
            self.bass_bin_start,
            self.bass_bin_end,
            inv_gain,
            gamma,
            &mut self.prev_bass_log_mag,
            self.has_prev_spectrum,
        );
        let (mid_energy, mid_flux) = band_energy_and_flux(
            &self.fft_buf,
            self.mid_bin_start,
            self.mid_bin_end,
            inv_gain,
            gamma,
            &mut self.prev_mid_log_mag,
            self.has_prev_spectrum,
        );
        self.has_prev_spectrum = true;

        let used_mid_fallback = bass_energy < 0.012;
        let flux_norm = if used_mid_fallback {
            mid_flux * 0.85
        } else {
            bass_flux
        };
        let loudness = (bass_energy * 1.4 + mid_energy * 0.6).clamp(0.0, 1.0);

        let mean_flux = if self.flux_hist_count > 0 {
            (self.flux_hist_sum / self.flux_hist_count as f64) as f32
        } else {
            0.0
        };
        let mean_thresh =
            mean_flux * self.config.threshold_multiplier + self.config.threshold_offset;
        let peak_floor = self.recent_peak_flux * 0.36;
        let adaptive_threshold = mean_thresh.max(peak_floor);

        self.recent_peak_flux = (self.recent_peak_flux * self.peak_decay_coeff).max(flux_norm);

        if self.flux_hist_count < self.flux_history.len() {
            self.flux_history[self.flux_hist_idx] = flux_norm;
            self.flux_hist_sum += flux_norm as f64;
            self.flux_hist_count += 1;
        } else {
            let old = self.flux_history[self.flux_hist_idx];
            self.flux_hist_sum = (self.flux_hist_sum - old as f64 + flux_norm as f64).max(0.0);
            self.flux_history[self.flux_hist_idx] = flux_norm;
        }
        self.flux_hist_idx = (self.flux_hist_idx + 1) % self.flux_history.len();

        self.frames_since_beat = self.frames_since_beat.saturating_add(1);
        let is_local_peak = !is_silent
            && self.flux_prev1 > self.thresh_prev1
            && self.flux_prev1 > self.flux_prev2
            && self.flux_prev1 >= flux_norm;
        let passes_refractory = self.frames_since_beat >= self.min_beat_frames
            || (self.frames_since_beat >= self.override_guard_frames
                && self.flux_prev1 >= self.last_beat_flux * 1.65);
        let beat_detected = is_local_peak && passes_refractory;
        if beat_detected {
            self.frames_since_beat = 0;
            self.last_beat_flux = self.flux_prev1;
        }

        let target_env = if is_silent {
            0.0
        } else if beat_detected {
            1.0
        } else if flux_norm > adaptive_threshold {
            let excess = (flux_norm - adaptive_threshold) / adaptive_threshold.max(0.05);
            (0.45 + 0.55 * (1.0 - (-excess * 1.6).exp())).clamp(0.0, 1.0)
        } else {
            (bass_energy * 0.45 + mid_energy * 0.15).clamp(0.0, 0.20)
        };

        let coeff = if target_env > self.envelope {
            self.attack_coeff
        } else {
            self.release_coeff
        };
        self.envelope += coeff * (target_env - self.envelope);
        if self.envelope < 1e-4 && is_silent {
            self.envelope = 0.0;
        }

        self.flux_prev2 = self.flux_prev1;
        self.flux_prev1 = flux_norm;
        self.thresh_prev1 = adaptive_threshold;
        self.frame_index += 1;

        DspFrame {
            envelope: self.envelope.clamp(0.0, 1.0),
            bass_energy,
            mid_energy,
            loudness,
            spectral_flux: flux_norm,
            adaptive_threshold,
            rms_db,
            beat_detected,
            is_silent,
            used_mid_fallback,
            frame_index: self.frame_index,
        }
    }
}

/// Beat F-measure at ±70 ms. Matching is greedy nearest-neighbour.
pub fn beat_f_measure(ground_truth: &[f64], detected: &[f64], tolerance_s: f64) -> f32 {
    if ground_truth.is_empty() && detected.is_empty() {
        return 1.0;
    }
    if ground_truth.is_empty() || detected.is_empty() {
        return 0.0;
    }
    let mut used = vec![false; detected.len()];
    let mut tp = 0usize;
    for &gt in ground_truth {
        let mut best: Option<(usize, f64)> = None;
        for (i, &det) in detected.iter().enumerate() {
            if used[i] {
                continue;
            }
            let err = (det - gt).abs();
            if err <= tolerance_s && best.map(|(_, e)| err < e).unwrap_or(true) {
                best = Some((i, err));
            }
        }
        if let Some((i, _)) = best {
            used[i] = true;
            tp += 1;
        }
    }
    let precision = tp as f32 / detected.len() as f32;
    let recall = tp as f32 / ground_truth.len() as f32;
    if precision + recall == 0.0 {
        0.0
    } else {
        2.0 * precision * recall / (precision + recall)
    }
}

fn bin_range(sample_rate: u32, fft_size: usize, low_hz: f32, high_hz: f32) -> (usize, usize) {
    let bin_hz = sample_rate as f32 / fft_size as f32;
    let nyquist_bin = fft_size / 2;
    let mut start = (low_hz / bin_hz).round().max(1.0) as usize;
    let mut end = (high_hz / bin_hz).round().max(1.0) as usize;
    start = start.min(nyquist_bin);
    end = end.clamp(start, nyquist_bin);
    (start, end)
}

fn envelope_coeff(ms: f32, hop_dt_ms: f32) -> f32 {
    if ms <= 0.1 {
        1.0
    } else {
        1.0 - (-hop_dt_ms / ms).exp()
    }
}

fn band_energy_and_flux(
    fft_buf: &[Complex<f32>],
    bin_start: usize,
    bin_end: usize,
    inv_gain: f32,
    gamma: f32,
    prev_log_mag: &mut [f32],
    has_prev: bool,
) -> (f32, f32) {
    let count = bin_end - bin_start + 1;
    let mut sq_sum = 0.0f32;
    let mut flux = 0.0f32;
    for (local_idx, bin) in (bin_start..=bin_end).enumerate() {
        let mag = fft_buf[bin].norm() * inv_gain;
        sq_sum += mag * mag;
        let compressed = if gamma > 0.0 {
            (1.0 + gamma * mag).ln()
        } else {
            mag
        };
        if has_prev {
            let diff = compressed - prev_log_mag[local_idx];
            if diff > 0.0 {
                flux += diff;
            }
        }
        prev_log_mag[local_idx] = compressed;
    }
    let energy = (sq_sum / count as f32).sqrt();
    (energy, flux / count as f32)
}
