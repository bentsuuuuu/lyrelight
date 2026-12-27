use std::f32::consts::PI;
use std::sync::Arc;
use std::time::Instant;

use rustfft::num_complex::Complex;
use rustfft::{Fft, FftPlanner};

#[repr(C)]
#[derive(Debug, Clone, Copy)]
pub struct LyreDspConfig {
    pub sample_rate: u32,
    pub window_size: u32,
    pub fft_size: u32,
    pub hop_size: u32,
    pub bass_low_hz: f32,
    pub bass_high_hz: f32,
    pub flux_window_frames: u32,
    pub threshold_multiplier: f32,
    pub threshold_offset: f32,
    pub log_compression: f32,
    pub min_beat_interval_ms: f32,
    pub attack_ms: f32,
    pub release_ms: f32,
    pub silence_db: f32,
}

impl LyreDspConfig {
    pub fn default_for_sample_rate(sample_rate: u32) -> Self {
        let sr = if sample_rate == 0 { 48_000 } else { sample_rate };
        // Scale hop and window roughly with sample rate while keeping power-of-two sizes.
        let (window_size, fft_size, hop_size) = if sr >= 88_200 {
            (2048, 4096, 512)
        } else {
            // 1024-sample Hann window (21.33 ms at 48 kHz; center delay ~10.67 ms)
            // zero-padded to 2048-point FFT (23.44 Hz bin spacing for crisp 40-150 Hz resolution)
            // with 256-sample hop (5.33 ms hop = 187.5 fps).
            (1024, 2048, 256)
        };
        let hop_rate = sr as f32 / hop_size as f32;
        // ~0.75 s causal adaptive-threshold window
        let flux_window_frames = (hop_rate * 0.75).round().max(16.0) as u32;

        Self {
            sample_rate: sr,
            window_size,
            fft_size,
            hop_size,
            bass_low_hz: 40.0,
            bass_high_hz: 150.0,
            flux_window_frames,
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

#[repr(C)]
#[derive(Debug, Clone, Copy, Default)]
pub struct LyreDspFrameResult {
    pub envelope: f32,
    pub bass_energy: f32,
    pub spectral_flux: f32,
    pub adaptive_threshold: f32,
    pub rms_db: f32,
    pub beat_detected: u8,
    pub is_silent: u8,
    pub _pad: [u8; 2],
    pub frame_index: u64,
    pub process_time_ns: u64,
}

/// Real-time safe DSP engine implementing the Spike S1 SRS pipeline:
/// FFT -> 40-150 Hz bass energy -> spectral flux -> adaptive threshold -> envelope.
///
/// All buffers are allocated once in `DspEngine::new`; `push_samples` performs zero heap allocations.
pub struct DspEngine {
    config: LyreDspConfig,
    window_size: usize,
    fft_size: usize,
    hop_size: usize,

    // Pre-allocated sample circular buffer
    sample_ring: Box<[f32]>,
    sample_write_idx: usize,
    samples_since_hop: usize,
    total_samples_seen: u64,

    // Pre-allocated FFT plan and scratch buffers
    window: Box<[f32]>,
    window_coherent_gain: f32,
    fft_plan: Arc<dyn Fft<f32>>,
    fft_buf: Box<[Complex<f32>]>,
    fft_scratch: Box<[Complex<f32>]>,

    // Bass bin range [bass_bin_start..=bass_bin_end]
    bass_bin_start: usize,
    bass_bin_end: usize,
    prev_bass_log_mag: Box<[f32]>,
    has_prev_spectrum: bool,

    // Causal rolling flux history for adaptive threshold
    flux_history: Box<[f32]>,
    flux_hist_idx: usize,
    flux_hist_count: usize,
    flux_hist_sum: f64,
    recent_peak_flux: f32,
    peak_decay_coeff: f32,

    // Causal 1-hop peak picker state
    flux_prev2: f32,
    flux_prev1: f32,
    thresh_prev1: f32,
    last_beat_flux: f32,
    frames_since_beat: u32,
    min_beat_frames: u32,
    override_guard_frames: u32,

    // Envelope follower & silence detector
    envelope: f32,
    attack_coeff: f32,
    release_coeff: f32,
    silent_frames: u32,
    silence_hold_frames: u32,

    // Drain scratch buffer used by FFI drain_rb (pre-allocated to avoid stack/heap surprises)
    drain_scratch: Box<[f32]>,

    frame_index: u64,
    last_result: LyreDspFrameResult,
}

impl DspEngine {
    pub fn new(mut config: LyreDspConfig) -> Self {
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

        // Hann window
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

        let bin_hz = config.sample_rate as f32 / fft_size as f32;
        let nyquist_bin = fft_size / 2;
        let mut bass_bin_start = (config.bass_low_hz / bin_hz).round().max(1.0) as usize;
        let mut bass_bin_end = (config.bass_high_hz / bin_hz).round().max(1.0) as usize;
        bass_bin_start = bass_bin_start.min(nyquist_bin);
        bass_bin_end = bass_bin_end.clamp(bass_bin_start, nyquist_bin);
        let bass_bins = bass_bin_end - bass_bin_start + 1;

        let hop_dt_ms = (hop_size as f32 / config.sample_rate as f32) * 1000.0;
        let min_beat_frames = (config.min_beat_interval_ms / hop_dt_ms).round().max(1.0) as u32;
        let override_guard_frames = (110.0 / hop_dt_ms).round().max(1.0) as u32;
        let attack_coeff = if config.attack_ms <= 0.1 {
            1.0
        } else {
            1.0 - (-hop_dt_ms / config.attack_ms).exp()
        };
        let release_coeff = if config.release_ms <= 0.1 {
            1.0
        } else {
            1.0 - (-hop_dt_ms / config.release_ms).exp()
        };
        // 500 ms continuous silence before marking idle/silent
        let silence_hold_frames = (500.0 / hop_dt_ms).round().max(1.0) as u32;
        // ~1.4 s decay for recent-peak flux floor so quiet breakdowns adapt quickly
        let peak_decay_coeff = (-hop_dt_ms / 1400.0).exp();

        Self {
            config,
            window_size,
            fft_size,
            hop_size,
            sample_ring: vec![0.0; window_size].into_boxed_slice(),
            sample_write_idx: 0,
            samples_since_hop: 0,
            total_samples_seen: 0,
            window: window_vec.into_boxed_slice(),
            window_coherent_gain,
            fft_plan,
            fft_buf: vec![Complex::new(0.0, 0.0); fft_size].into_boxed_slice(),
            fft_scratch: vec![Complex::new(0.0, 0.0); scratch_len].into_boxed_slice(),
            bass_bin_start,
            bass_bin_end,
            prev_bass_log_mag: vec![0.0; bass_bins].into_boxed_slice(),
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
            drain_scratch: vec![0.0; 4096].into_boxed_slice(),
            frame_index: 0,
            last_result: LyreDspFrameResult {
                is_silent: 1,
                rms_db: -120.0,
                ..Default::default()
            },
        }
    }

    pub fn config(&self) -> LyreDspConfig {
        self.config
    }

    pub fn bass_bin_range(&self) -> (usize, usize) {
        (self.bass_bin_start, self.bass_bin_end)
    }

    pub fn reset(&mut self) {
        self.sample_ring.fill(0.0);
        self.sample_write_idx = 0;
        self.samples_since_hop = 0;
        self.total_samples_seen = 0;
        self.prev_bass_log_mag.fill(0.0);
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
        self.last_result = LyreDspFrameResult {
            is_silent: 1,
            rms_db: -120.0,
            ..Default::default()
        };
    }

    /// Push mono float32 samples into the DSP engine. Invokes `on_frame` for every completed FFT hop.
    /// Zero heap allocations.
    pub fn push_samples_with_cb<F>(&mut self, mono_samples: &[f32], mut on_frame: F) -> u32
    where
        F: FnMut(&LyreDspFrameResult),
    {
        let mut hops = 0u32;
        let win_mask = self.window_size - 1;

        for &s in mono_samples {
            self.sample_ring[self.sample_write_idx] = s;
            self.sample_write_idx = (self.sample_write_idx + 1) & win_mask;
            self.samples_since_hop += 1;
            self.total_samples_seen += 1;

            if self.samples_since_hop >= self.hop_size {
                self.samples_since_hop = 0;
                let res = self.process_hop();
                self.last_result = res;
                on_frame(&res);
                hops += 1;
            }
        }
        hops
    }

    pub fn push_samples(&mut self, mono_samples: &[f32]) -> (u32, LyreDspFrameResult) {
        let mut agg_beat: u8 = 0;
        let mut agg_env: f32 = 0.0;
        let mut agg_process_ns: u64 = 0;
        let hops = self.push_samples_with_cb(mono_samples, |res| {
            agg_beat |= res.beat_detected;
            if res.envelope > agg_env {
                agg_env = res.envelope;
            }
            agg_process_ns = agg_process_ns.saturating_add(res.process_time_ns);
        });
        let mut out = self.last_result;
        if hops > 0 {
            out.beat_detected = agg_beat;
            out.envelope = agg_env.max(out.envelope);
            out.process_time_ns = agg_process_ns;
        }
        (hops, out)
    }

    /// Drain all currently available samples from `rb` using a stack scratch buffer.
    /// Aggregates `beat_detected` (OR), peak `envelope` (MAX), and `process_time_ns` (SUM)
    /// across all hops executed in this drain so multi-hop buffers (e.g. 512 frames) never drop a beat.
    /// Zero heap allocations.
    pub fn drain_ring_buffer(
        &mut self,
        rb: &crate::ring_buffer::SpscRingBuffer,
    ) -> (u32, LyreDspFrameResult, u64) {
        let mut total_hops = 0u32;
        let mut last_host_time_ns = 0u64;
        let mut agg_beat: u8 = 0;
        let mut agg_env: f32 = 0.0;
        let mut agg_process_ns: u64 = 0;

        // Bound iterations per call so a runaway producer cannot starve the caller.
        for _ in 0..8 {
            let mut stack_buf = [0.0f32; 512];
            let (n, ts) = rb.pop_slice(&mut stack_buf);
            if ts != 0 {
                last_host_time_ns = ts;
            }
            if n == 0 {
                break;
            }
            total_hops += self.push_samples_with_cb(&stack_buf[..n], |res| {
                agg_beat |= res.beat_detected;
                if res.envelope > agg_env {
                    agg_env = res.envelope;
                }
                agg_process_ns = agg_process_ns.saturating_add(res.process_time_ns);
            });
            if n < stack_buf.len() {
                break;
            }
        }

        let _ = &self.drain_scratch;
        let mut out = self.last_result;
        if total_hops > 0 {
            out.beat_detected = agg_beat;
            out.envelope = agg_env.max(out.envelope);
            out.process_time_ns = agg_process_ns;
        }
        (total_hops, out, last_host_time_ns)
    }

    #[inline]
    fn process_hop(&mut self) -> LyreDspFrameResult {
        let t0 = Instant::now();
        let win_len = self.window_size;
        let win_mask = win_len - 1;

        // Compute hop RMS over the most recent `hop_size` samples for silence detection.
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

        // 1. Apply Hann window from oldest to newest sample into fft_buf[0..win_len].
        let oldest_idx = self.sample_write_idx;
        for i in 0..win_len {
            let sample = self.sample_ring[(oldest_idx + i) & win_mask];
            self.fft_buf[i] = Complex::new(sample * self.window[i], 0.0);
        }
        for i in win_len..self.fft_size {
            self.fft_buf[i] = Complex::new(0.0, 0.0);
        }

        // 2. Forward FFT (zero-allocation with pre-allocated scratch).
        self.fft_plan
            .process_with_scratch(&mut self.fft_buf, &mut self.fft_scratch);

        // 3. 40-150 Hz bass energy + half-wave rectified log-magnitude spectral flux.
        let bass_count = self.bass_bin_end - self.bass_bin_start + 1;
        let inv_gain = 1.0 / self.window_coherent_gain;
        let gamma = self.config.log_compression.max(0.0);

        let mut bass_sq_sum = 0.0f32;
        let mut flux = 0.0f32;

        for (local_idx, bin) in (self.bass_bin_start..=self.bass_bin_end).enumerate() {
            let mag = self.fft_buf[bin].norm() * inv_gain;
            bass_sq_sum += mag * mag;

            let compressed = if gamma > 0.0 {
                (1.0 + gamma * mag).ln()
            } else {
                mag
            };

            if self.has_prev_spectrum {
                let diff = compressed - self.prev_bass_log_mag[local_idx];
                if diff > 0.0 {
                    flux += diff;
                }
            }
            self.prev_bass_log_mag[local_idx] = compressed;
        }
        self.has_prev_spectrum = true;

        let bass_energy = (bass_sq_sum / bass_count as f32).sqrt();
        // Normalize flux by number of bass bins so thresholds are invariant to FFT zero-padding.
        let flux_norm = flux / bass_count as f32;

        // 4. Causal adaptive threshold: combines rolling mean of past flux with a decaying
        // recent-peak floor so weak off-beat bass notes do not trigger alongside loud kicks.
        let mean_flux = if self.flux_hist_count > 0 {
            (self.flux_hist_sum / self.flux_hist_count as f64) as f32
        } else {
            0.0
        };
        let mean_thresh =
            mean_flux * self.config.threshold_multiplier + self.config.threshold_offset;
        let peak_floor = self.recent_peak_flux * 0.36;
        let adaptive_threshold = mean_thresh.max(peak_floor);

        // Update decaying peak tracker and rolling flux history after threshold comparison.
        self.recent_peak_flux = (self.recent_peak_flux * self.peak_decay_coeff).max(flux_norm);

        // Update rolling flux history ring buffer (O(1)).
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

        // 5. Causal 1-hop local-maximum beat trigger with refractory guard and strong-onset override.
        // Strong-onset override prevents a weak off-beat bass note from locking out a much stronger
        // true kick drum arriving just inside the refractory interval.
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

        // 6. Low-latency visual envelope follower (immediate attack on threshold excess, smooth decay).
        let target_env = if is_silent {
            0.0
        } else if beat_detected {
            1.0
        } else if flux_norm > adaptive_threshold {
            let excess = (flux_norm - adaptive_threshold) / adaptive_threshold.max(0.05);
            (0.45 + 0.55 * (1.0 - (-excess * 1.6).exp())).clamp(0.0, 1.0)
        } else {
            // Gentle loudness floor from bass energy so sustained bass breathes softly without masking beats
            (bass_energy * 0.45).clamp(0.0, 0.20)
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

        // Shift causal peak-picker history.
        self.flux_prev2 = self.flux_prev1;
        self.flux_prev1 = flux_norm;
        self.thresh_prev1 = adaptive_threshold;

        self.frame_index += 1;
        let elapsed_ns = t0.elapsed().as_nanos() as u64;

        LyreDspFrameResult {
            envelope: self.envelope.clamp(0.0, 1.0),
            bass_energy,
            spectral_flux: flux_norm,
            adaptive_threshold,
            rms_db,
            beat_detected: if beat_detected { 1 } else { 0 },
            is_silent: if is_silent { 1 } else { 0 },
            _pad: [0; 2],
            frame_index: self.frame_index,
            process_time_ns: elapsed_ns,
        }
    }
}
