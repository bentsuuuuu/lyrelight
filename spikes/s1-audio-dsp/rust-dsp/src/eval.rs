use std::f32::consts::PI;
use std::fs::File;
use std::io::{BufRead, BufReader, Read};
use std::path::Path;

use crate::dsp::{DspEngine, LyreDspConfig};

#[derive(Debug, Clone)]
pub struct LabelledTrack {
    pub name: String,
    pub category: String,
    pub sample_rate: u32,
    pub samples: Vec<f32>,
    /// Ground-truth beat timestamps in seconds.
    pub beat_times_s: Vec<f64>,
}

#[derive(Debug, Clone)]
pub struct BeatEvalMetrics {
    pub track_name: String,
    pub category: String,
    pub gt_beats: usize,
    pub detected_beats: usize,
    pub tp_70ms: usize,
    pub fp_70ms: usize,
    pub fn_70ms: usize,
    pub precision_70ms: f64,
    pub recall_70ms: f64,
    pub f_measure_70ms: f64,
    pub f_measure_50ms: f64,
    pub mean_abs_error_ms: f64,
    pub mean_signed_offset_ms: f64,
}

/// Deterministic xorshift64 PRNG so synthetic benchmarks are 100% reproducible.
struct Rng(u64);

impl Rng {
    fn new(seed: u64) -> Self {
        Self(seed.max(1))
    }
    fn next_f32(&mut self) -> f32 {
        let mut x = self.0;
        x ^= x << 13;
        x ^= x >> 7;
        x ^= x << 17;
        self.0 = x;
        // Map to [-1.0, 1.0]
        ((x as f64 / u64::MAX as f64) * 2.0 - 1.0) as f32
    }
}

/// Add a realistic pitch-swept kick drum (classic TR-808/909/pop kick) at `start_sample`.
fn add_kick(
    buf: &mut [f32],
    sr: u32,
    start_sample: usize,
    amp: f32,
    f_start: f32,
    f_end: f32,
    decay_s: f32,
    click_amp: f32,
) {
    let dur = (sr as f32 * (decay_s * 4.5).min(0.8)) as usize;
    let mut phase = 0.0f32;
    for i in 0..dur {
        let idx = start_sample + i;
        if idx >= buf.len() {
            break;
        }
        let t = i as f32 / sr as f32;
        let freq = f_end + (f_start - f_end) * (-t / 0.028).exp();
        phase += 2.0 * PI * freq / sr as f32;
        let env = (-t / decay_s).exp();
        let click = if t < 0.004 {
            click_amp * (1.0 - t / 0.004) * (2.0 * PI * 1800.0 * t).sin()
        } else {
            0.0
        };
        buf[idx] += amp * (env * phase.sin() + click);
    }
}

/// Add a snare drum (200 Hz resonant body + band-limited noise burst).
fn add_snare(buf: &mut [f32], sr: u32, start_sample: usize, amp: f32, body_hz: f32, rng: &mut Rng) {
    let dur = (sr as f32 * 0.22) as usize;
    let mut prev_noise = 0.0f32;
    for i in 0..dur {
        let idx = start_sample + i;
        if idx >= buf.len() {
            break;
        }
        let t = i as f32 / sr as f32;
        let body = (-t / 0.045).exp() * (2.0 * PI * body_hz * t).sin();
        // High-pass filtered noise (crisp snare wires, minimal <150 Hz energy)
        let n = rng.next_f32();
        let hp = n - 0.85 * prev_noise;
        prev_noise = n;
        let wires = (-t / 0.065).exp() * hp * 0.65;
        buf[idx] += amp * (0.55 * body + wires);
    }
}

/// Add a hi-hat tick (pure high-frequency transient, no bass energy).
fn add_hihat(buf: &mut [f32], sr: u32, start_sample: usize, amp: f32, rng: &mut Rng) {
    let dur = (sr as f32 * 0.045) as usize;
    let mut prev = 0.0f32;
    for i in 0..dur {
        let idx = start_sample + i;
        if idx >= buf.len() {
            break;
        }
        let t = i as f32 / sr as f32;
        let n = rng.next_f32();
        let hp = n - 0.94 * prev;
        prev = n;
        buf[idx] += amp * (-t / 0.012).exp() * hp;
    }
}

/// Add a bass note (fundamental + 2nd harmonic) at `start_sample`.
fn add_bass_note(
    buf: &mut [f32],
    sr: u32,
    start_sample: usize,
    amp: f32,
    freq: f32,
    dur_s: f32,
) {
    let dur = (sr as f32 * dur_s) as usize;
    for i in 0..dur {
        let idx = start_sample + i;
        if idx >= buf.len() {
            break;
        }
        let t = i as f32 / sr as f32;
        let attack = (t / 0.008).min(1.0);
        let release = if dur_s - t < 0.025 {
            ((dur_s - t) / 0.025).max(0.0)
        } else {
            1.0
        };
        let env = attack * release * (-t / (dur_s * 1.4)).exp();
        let sig = (2.0 * PI * freq * t).sin() + 0.35 * (2.0 * PI * freq * 2.0 * t).sin();
        buf[idx] += amp * env * sig;
    }
}

/// Add a continuous harmonic synth / guitar pad in mid/high frequencies (260-1200 Hz).
fn add_mid_pad(buf: &mut [f32], sr: u32, amp: f32, freqs: &[f32]) {
    for (i, sample) in buf.iter_mut().enumerate() {
        let t = i as f32 / sr as f32;
        let lfo = 0.75 + 0.25 * (2.0 * PI * 0.35 * t).sin();
        let mut s = 0.0f32;
        for &f in freqs {
            s += (2.0 * PI * f * t).sin();
        }
        *sample += amp * lfo * (s / freqs.len().max(1) as f32);
    }
}

/// Add an acoustic guitar / chord strum transient (220-2400 Hz, zero sub-150 Hz energy).
fn add_strum(buf: &mut [f32], sr: u32, start_sample: usize, amp: f32, chord: &[f32]) {
    let dur = (sr as f32 * 0.28) as usize;
    for i in 0..dur {
        let idx = start_sample + i;
        if idx >= buf.len() {
            break;
        }
        let t = i as f32 / sr as f32;
        let env = (t / 0.003).min(1.0) * (-t / 0.09).exp();
        let mut s = 0.0f32;
        for &f in chord {
            s += (2.0 * PI * f * t).sin() + 0.4 * (2.0 * PI * f * 2.0 * t).sin();
        }
        buf[idx] += amp * env * (s / chord.len().max(1) as f32);
    }
}

fn soft_clip(buf: &mut [f32]) {
    for s in buf.iter_mut() {
        *s = (*s).tanh() * 0.92;
    }
}

/// Build a 10-track labelled synthetic evaluation set covering standard genres and SRS edge cases.
pub fn build_builtin_dataset(sample_rate: u32) -> Vec<LabelledTrack> {
    let mut tracks = Vec::new();
    let mut rng = Rng::new(0x51A0_D10B_EA75);

    // 1. EDM Four-on-the-Floor 128 BPM (24s)
    {
        let dur_s = 24.0;
        let mut samples = vec![0.0f32; (dur_s * sample_rate as f64) as usize];
        let mut beats = Vec::new();
        let spb = 60.0 / 128.0;
        let mut t = 0.5;
        let mut idx = 0usize;
        while t < dur_s - 0.5 {
            beats.push(t);
            let s = (t * sample_rate as f64) as usize;
            add_kick(&mut samples, sample_rate, s, 0.85, 145.0, 52.0, 0.10, 0.25);
            if idx % 2 == 1 {
                add_snare(&mut samples, sample_rate, s, 0.35, 210.0, &mut rng);
            }
            let off_s = ((t + spb * 0.5) * sample_rate as f64) as usize;
            add_hihat(&mut samples, sample_rate, off_s, 0.25, &mut rng);
            add_bass_note(&mut samples, sample_rate, off_s, 0.18, 65.4, spb as f32 * 0.42);
            t += spb;
            idx += 1;
        }
        add_mid_pad(&mut samples, sample_rate, 0.16, &[261.6, 329.6, 392.0, 523.2]);
        soft_clip(&mut samples);
        tracks.push(LabelledTrack {
            name: "01_edm_4otf_128bpm".into(),
            category: "bass-driven".into(),
            sample_rate,
            samples,
            beat_times_s: beats,
        });
    }

    // 2. Pop 116 BPM (kick on 1, 2.5? no, standard pop: kick on 1 & 3 + soft kick on 2 & 4 with snare)
    {
        let dur_s = 24.0;
        let mut samples = vec![0.0f32; (dur_s * sample_rate as f64) as usize];
        let mut beats = Vec::new();
        let spb = 60.0 / 116.0;
        let mut t = 0.5;
        let mut idx = 0usize;
        while t < dur_s - 0.5 {
            beats.push(t);
            let s = (t * sample_rate as f64) as usize;
            if idx % 2 == 0 {
                add_kick(&mut samples, sample_rate, s, 0.80, 130.0, 55.0, 0.11, 0.20);
            } else {
                // Snare + subtle bass-guitar pluck on backbeat
                add_snare(&mut samples, sample_rate, s, 0.55, 145.0, &mut rng);
                add_bass_note(&mut samples, sample_rate, s, 0.30, 82.4, spb as f32 * 0.45);
            }
            add_hihat(&mut samples, sample_rate, s, 0.18, &mut rng);
            let eighth = ((t + spb * 0.5) * sample_rate as f64) as usize;
            add_hihat(&mut samples, sample_rate, eighth, 0.14, &mut rng);
            t += spb;
            idx += 1;
        }
        add_mid_pad(&mut samples, sample_rate, 0.18, &[293.7, 369.9, 440.0]);
        soft_clip(&mut samples);
        tracks.push(LabelledTrack {
            name: "02_pop_116bpm".into(),
            category: "bass-driven".into(),
            sample_rate,
            samples,
            beat_times_s: beats,
        });
    }

    // 3. House 124 BPM with quiet breakdown (-12 dB) -> loud drop (tests adaptive threshold)
    {
        let dur_s = 26.0;
        let mut samples = vec![0.0f32; (dur_s * sample_rate as f64) as usize];
        let mut beats = Vec::new();
        let spb = 60.0 / 124.0;
        let mut t = 0.5;
        let mut idx = 0usize;
        while t < dur_s - 0.5 {
            beats.push(t);
            let s = (t * sample_rate as f64) as usize;
            let section_gain = if (8.0..15.0).contains(&t) { 0.25 } else { 0.90 };
            add_kick(
                &mut samples,
                sample_rate,
                s,
                section_gain,
                140.0,
                50.0,
                0.095,
                0.22,
            );
            if idx % 2 == 1 {
                add_snare(&mut samples, sample_rate, s, section_gain * 0.45, 200.0, &mut rng);
            }
            let off = ((t + spb * 0.5) * sample_rate as f64) as usize;
            add_hihat(&mut samples, sample_rate, off, section_gain * 0.28, &mut rng);
            t += spb;
            idx += 1;
        }
        add_mid_pad(&mut samples, sample_rate, 0.12, &[220.0, 277.2, 329.6]);
        soft_clip(&mut samples);
        tracks.push(LabelledTrack {
            name: "03_house_124bpm_dynamics".into(),
            category: "bass-driven".into(),
            sample_rate,
            samples,
            beat_times_s: beats,
        });
    }

    // 4. Rock 142 BPM (fast tempo, snare + driving bass + distorted mids)
    {
        let dur_s = 22.0;
        let mut samples = vec![0.0f32; (dur_s * sample_rate as f64) as usize];
        let mut beats = Vec::new();
        let spb = 60.0 / 142.0;
        let mut t = 0.5;
        let mut idx = 0usize;
        while t < dur_s - 0.5 {
            beats.push(t);
            let s = (t * sample_rate as f64) as usize;
            if idx % 2 == 0 {
                add_kick(&mut samples, sample_rate, s, 0.78, 135.0, 62.0, 0.085, 0.30);
                add_bass_note(&mut samples, sample_rate, s, 0.28, 73.4, spb as f32 * 0.7);
            } else {
                add_snare(&mut samples, sample_rate, s, 0.65, 140.0, &mut rng);
                add_bass_note(&mut samples, sample_rate, s, 0.25, 82.4, spb as f32 * 0.7);
            }
            add_hihat(&mut samples, sample_rate, s, 0.22, &mut rng);
            t += spb;
            idx += 1;
        }
        add_mid_pad(&mut samples, sample_rate, 0.22, &[329.6, 493.9, 659.3]);
        soft_clip(&mut samples);
        tracks.push(LabelledTrack {
            name: "04_rock_142bpm".into(),
            category: "bass-driven".into(),
            sample_rate,
            samples,
            beat_times_s: beats,
        });
    }

    // 5. Hip-Hop / 808 Trap 92 BPM (long 808 sub decay + sparse kicks)
    {
        let dur_s = 26.0;
        let mut samples = vec![0.0f32; (dur_s * sample_rate as f64) as usize];
        let mut beats = Vec::new();
        let spb = 60.0 / 92.0;
        let mut t = 0.5;
        let mut idx = 0usize;
        while t < dur_s - 0.5 {
            beats.push(t);
            let s = (t * sample_rate as f64) as usize;
            if idx % 2 == 0 {
                // Deep 808 kick with longer sustain
                add_kick(&mut samples, sample_rate, s, 0.88, 120.0, 48.0, 0.26, 0.18);
            } else {
                add_snare(&mut samples, sample_rate, s, 0.62, 138.0, &mut rng);
                add_bass_note(&mut samples, sample_rate, s, 0.28, 65.4, 0.18);
            }
            // Trap hi-hat 16ths
            for sub in 0..4 {
                let hs = ((t + spb * (sub as f64 * 0.25)) * sample_rate as f64) as usize;
                add_hihat(&mut samples, sample_rate, hs, 0.16, &mut rng);
            }
            t += spb;
            idx += 1;
        }
        soft_clip(&mut samples);
        tracks.push(LabelledTrack {
            name: "05_hiphop_808_92bpm".into(),
            category: "bass-driven".into(),
            sample_rate,
            samples,
            beat_times_s: beats,
        });
    }

    // 6. Slow Ballad 76 BPM (soft kick + warm bass)
    {
        let dur_s = 26.0;
        let mut samples = vec![0.0f32; (dur_s * sample_rate as f64) as usize];
        let mut beats = Vec::new();
        let spb = 60.0 / 76.0;
        let mut t = 0.6;
        let mut idx = 0usize;
        while t < dur_s - 0.6 {
            beats.push(t);
            let s = (t * sample_rate as f64) as usize;
            let amp = if idx % 2 == 0 { 0.55 } else { 0.42 };
            add_kick(&mut samples, sample_rate, s, amp, 110.0, 52.0, 0.16, 0.10);
            add_strum(&mut samples, sample_rate, s, 0.22, &[261.6, 329.6, 392.0]);
            t += spb;
            idx += 1;
        }
        add_mid_pad(&mut samples, sample_rate, 0.14, &[196.0, 246.9, 293.7]);
        soft_clip(&mut samples);
        tracks.push(LabelledTrack {
            name: "06_ballad_76bpm_soft".into(),
            category: "bass-driven".into(),
            sample_rate,
            samples,
            beat_times_s: beats,
        });
    }

    // 7. Tempo Transition: 100 BPM -> 135 BPM (tests causal adaptation without PLL lag)
    {
        let dur_s = 24.0;
        let mut samples = vec![0.0f32; (dur_s * sample_rate as f64) as usize];
        let mut beats = Vec::new();
        let mut t = 0.5;
        let mut idx = 0usize;
        while t < dur_s - 0.5 {
            beats.push(t);
            let s = (t * sample_rate as f64) as usize;
            add_kick(&mut samples, sample_rate, s, 0.82, 140.0, 54.0, 0.10, 0.20);
            if idx % 2 == 1 {
                add_snare(&mut samples, sample_rate, s, 0.40, 210.0, &mut rng);
            }
            let bpm = if t < 12.0 { 100.0 } else { 135.0 };
            t += 60.0 / bpm;
            idx += 1;
        }
        add_mid_pad(&mut samples, sample_rate, 0.12, &[261.6, 392.0]);
        soft_clip(&mut samples);
        tracks.push(LabelledTrack {
            name: "07_tempo_shift_100_135bpm".into(),
            category: "bass-driven".into(),
            sample_rate,
            samples,
            beat_times_s: beats,
        });
    }

    // 8. Silence + Drop (tests silence detector + instant wake on drop without stale threshold)
    {
        let dur_s = 22.0;
        let mut samples = vec![0.0f32; (dur_s * sample_rate as f64) as usize];
        let mut beats = Vec::new();
        let spb = 60.0 / 120.0;
        let mut t = 0.5;
        while t < dur_s - 0.5 {
            // Silent gap from 7.0s to 11.0s
            if !(7.0..11.0).contains(&t) {
                beats.push(t);
                let s = (t * sample_rate as f64) as usize;
                add_kick(&mut samples, sample_rate, s, 0.85, 145.0, 55.0, 0.10, 0.22);
            }
            t += spb;
        }
        soft_clip(&mut samples);
        tracks.push(LabelledTrack {
            name: "08_silence_and_drop_120bpm".into(),
            category: "bass-driven".into(),
            sample_rate,
            samples,
            beat_times_s: beats,
        });
    }

    // 9. STRESS / SRS EDGE CASE: Acoustic guitar + high snare (NO 40-150 Hz bass energy!)
    {
        let dur_s = 20.0;
        let mut samples = vec![0.0f32; (dur_s * sample_rate as f64) as usize];
        let mut beats = Vec::new();
        let spb = 60.0 / 110.0;
        let mut t = 0.5;
        let mut idx = 0usize;
        while t < dur_s - 0.5 {
            beats.push(t);
            let s = (t * sample_rate as f64) as usize;
            add_strum(&mut samples, sample_rate, s, 0.55, &[329.6, 415.3, 493.9, 659.3]);
            if idx % 2 == 1 {
                add_snare(&mut samples, sample_rate, s, 0.50, 260.0, &mut rng);
            }
            add_hihat(&mut samples, sample_rate, s, 0.20, &mut rng);
            t += spb;
            idx += 1;
        }
        soft_clip(&mut samples);
        tracks.push(LabelledTrack {
            name: "09_stress_no_bass_acoustic_110bpm".into(),
            category: "srs-stress-edge".into(),
            sample_rate,
            samples,
            beat_times_s: beats,
        });
    }

    // 10. STRESS / SRS EDGE CASE: Syncopated funk with strong off-beat slap bass notes
    {
        let dur_s = 22.0;
        let mut samples = vec![0.0f32; (dur_s * sample_rate as f64) as usize];
        let mut beats = Vec::new();
        let spb = 60.0 / 108.0;
        let mut t = 0.5;
        let mut idx = 0usize;
        while t < dur_s - 0.5 {
            beats.push(t);
            let s = (t * sample_rate as f64) as usize;
            if idx % 2 == 0 {
                add_kick(&mut samples, sample_rate, s, 0.80, 135.0, 55.0, 0.09, 0.20);
            } else {
                add_snare(&mut samples, sample_rate, s, 0.55, 195.0, &mut rng);
            }
            // Strong syncopated slap bass on off-beat 8th notes (tests onset vs beat distinction!)
            let off = ((t + spb * 0.5) * sample_rate as f64) as usize;
            add_bass_note(&mut samples, sample_rate, off, 0.65, 98.0, 0.14);
            t += spb;
            idx += 1;
        }
        soft_clip(&mut samples);
        tracks.push(LabelledTrack {
            name: "10_stress_syncopated_bass_108bpm".into(),
            category: "srs-stress-edge".into(),
            sample_rate,
            samples,
            beat_times_s: beats,
        });
    }

    tracks
}

/// Evaluate the DSP engine on a single labelled track and compute MIREX ±70 ms & ±50 ms F-measure.
pub fn evaluate_track(track: &LabelledTrack, config: LyreDspConfig) -> BeatEvalMetrics {
    let mut cfg = config;
    cfg.sample_rate = track.sample_rate;
    let mut engine = DspEngine::new(cfg);

    let mut detected_times_s = Vec::new();
    let hop_s = engine.config().hop_size as f64 / track.sample_rate as f64;

    // Feed in 256-sample chunks mimicking Core Audio callbacks.
    let mut frame_idx = 0u64;
    for chunk in track.samples.chunks(256) {
        engine.push_samples_with_cb(chunk, |res| {
            frame_idx = res.frame_index;
            if res.beat_detected != 0 {
                // Causal 1-hop peak detector reports the peak from (frame_index - 1)
                // whose Hann window center is roughly half a window earlier; however,
                // we evaluate the RAW REAL-TIME TRIGGER TIMESTAMP `frame_index * hop_s`
                // (what the user actually sees on screen without lookahead!).
                let t_s = frame_idx as f64 * hop_s;
                detected_times_s.push(t_s);
            }
        });
    }

    let (tp70, fp70, fn70, p70, r70, f70, mae_ms, mean_signed_ms) =
        match_beats(&track.beat_times_s, &detected_times_s, 0.070);
    let (_, _, _, _, _, f50, _, _) = match_beats(&track.beat_times_s, &detected_times_s, 0.050);

    BeatEvalMetrics {
        track_name: track.name.clone(),
        category: track.category.clone(),
        gt_beats: track.beat_times_s.len(),
        detected_beats: detected_times_s.len(),
        tp_70ms: tp70,
        fp_70ms: fp70,
        fn_70ms: fn70,
        precision_70ms: p70,
        recall_70ms: r70,
        f_measure_70ms: f70,
        f_measure_50ms: f50,
        mean_abs_error_ms: mae_ms,
        mean_signed_offset_ms: mean_signed_ms,
    }
}

/// 1-to-1 nearest-neighbor beat matching within `tolerance_s` (standard MIREX F-measure).
pub fn match_beats(
    gt: &[f64],
    det: &[f64],
    tolerance_s: f64,
) -> (usize, usize, usize, f64, f64, f64, f64, f64) {
    let mut pairs: Vec<(f64, usize, usize)> = Vec::new();
    for (gi, &g) in gt.iter().enumerate() {
        for (di, &d) in det.iter().enumerate() {
            let err = (d - g).abs();
            if err <= tolerance_s {
                pairs.push((err, gi, di));
            }
        }
    }
    pairs.sort_by(|a, b| a.0.total_cmp(&b.0));

    let mut gt_used = vec![false; gt.len()];
    let mut det_used = vec![false; det.len()];
    let mut tp = 0usize;
    let mut abs_err_sum_ms = 0.0f64;
    let mut signed_err_sum_ms = 0.0f64;

    for (err, gi, di) in pairs {
        if !gt_used[gi] && !det_used[di] {
            gt_used[gi] = true;
            det_used[di] = true;
            tp += 1;
            abs_err_sum_ms += err * 1000.0;
            signed_err_sum_ms += (det[di] - gt[gi]) * 1000.0;
        }
    }

    let fp = det.len().saturating_sub(tp);
    let fn_count = gt.len().saturating_sub(tp);
    let precision = if det.is_empty() {
        0.0
    } else {
        tp as f64 / det.len() as f64
    };
    let recall = if gt.is_empty() {
        0.0
    } else {
        tp as f64 / gt.len() as f64
    };
    let f_measure = if precision + recall > 0.0 {
        2.0 * precision * recall / (precision + recall)
    } else {
        0.0
    };
    let mae_ms = if tp > 0 {
        abs_err_sum_ms / tp as f64
    } else {
        0.0
    };
    let signed_ms = if tp > 0 {
        signed_err_sum_ms / tp as f64
    } else {
        0.0
    };

    (tp, fp, fn_count, precision, recall, f_measure, mae_ms, signed_ms)
}

/// Load a minimal uncompressed PCM 16-bit or IEEE float32 WAV file and mix down to mono f32.
pub fn load_wav_mono(path: &Path) -> Result<(u32, Vec<f32>), String> {
    let mut file = File::open(path).map_err(|e| format!("open {}: {e}", path.display()))?;
    let mut data = Vec::new();
    file.read_to_end(&mut data)
        .map_err(|e| format!("read {}: {e}", path.display()))?;

    if data.len() < 44 || &data[0..4] != b"RIFF" || &data[8..12] != b"WAVE" {
        return Err("not a valid RIFF/WAVE file".into());
    }

    let mut pos = 12usize;
    let mut audio_format = 0u16;
    let mut num_channels = 0u16;
    let mut sample_rate = 0u32;
    let mut bits_per_sample = 0u16;
    let mut pcm_range: Option<(usize, usize)> = None;

    while pos + 8 <= data.len() {
        let id = &data[pos..pos + 4];
        let size = u32::from_le_bytes(data[pos + 4..pos + 8].try_into().unwrap()) as usize;
        let body_start = pos + 8;
        let body_end = (body_start + size).min(data.len());

        if id == b"fmt " && body_end - body_start >= 16 {
            audio_format = u16::from_le_bytes(data[body_start..body_start + 2].try_into().unwrap());
            num_channels =
                u16::from_le_bytes(data[body_start + 2..body_start + 4].try_into().unwrap());
            sample_rate =
                u32::from_le_bytes(data[body_start + 4..body_start + 8].try_into().unwrap());
            bits_per_sample =
                u16::from_le_bytes(data[body_start + 14..body_start + 16].try_into().unwrap());
        } else if id == b"data" {
            pcm_range = Some((body_start, body_end));
            break;
        }

        pos = body_start + size + (size & 1);
    }

    let (start, end) = pcm_range.ok_or_else(|| "WAV missing data chunk".to_string())?;
    if num_channels == 0 || sample_rate == 0 {
        return Err("WAV missing valid fmt chunk".into());
    }
    let bytes = &data[start..end];
    let ch = num_channels as usize;
    let mut mono = Vec::new();

    match (audio_format, bits_per_sample) {
        (1, 16) => {
            let frame_bytes = ch * 2;
            mono.reserve(bytes.len() / frame_bytes);
            for frame in bytes.chunks_exact(frame_bytes) {
                let mut sum = 0.0f32;
                for c in 0..ch {
                    let v = i16::from_le_bytes([frame[c * 2], frame[c * 2 + 1]]);
                    sum += v as f32 / 32768.0;
                }
                mono.push(sum / ch as f32);
            }
        }
        (3, 32) => {
            let frame_bytes = ch * 4;
            mono.reserve(bytes.len() / frame_bytes);
            for frame in bytes.chunks_exact(frame_bytes) {
                let mut sum = 0.0f32;
                for c in 0..ch {
                    let v = f32::from_le_bytes(frame[c * 4..c * 4 + 4].try_into().unwrap());
                    sum += v;
                }
                mono.push(sum / ch as f32);
            }
        }
        _ => {
            return Err(format!(
                "unsupported WAV format={audio_format} bits={bits_per_sample} (need PCM16 or float32)"
            ));
        }
    }

    Ok((sample_rate, mono))
}

/// Load whitespace-delimited beat timestamps in seconds (first column per non-empty, non-# line).
pub fn load_beats_file(path: &Path) -> Result<Vec<f64>, String> {
    let file = File::open(path).map_err(|e| format!("open {}: {e}", path.display()))?;
    let reader = BufReader::new(file);
    let mut beats = Vec::new();
    for line in reader.lines() {
        let line = line.map_err(|e| e.to_string())?;
        let trimmed = line.trim();
        if trimmed.is_empty() || trimmed.starts_with('#') {
            continue;
        }
        if let Some(tok) = trimmed.split_whitespace().next() {
            if let Ok(v) = tok.parse::<f64>() {
                beats.push(v);
            }
        }
    }
    Ok(beats)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn four_on_the_floor_edm_reaches_high_f_measure() {
        let tracks = build_builtin_dataset(48_000);
        let cfg = LyreDspConfig::default_for_sample_rate(48_000);
        let m = evaluate_track(&tracks[0], cfg);
        assert!(
            m.f_measure_70ms >= 0.90,
            "EDM 4-on-the-floor F-measure should be >= 0.90, got {:.3} (P={:.3}, R={:.3})",
            m.f_measure_70ms,
            m.precision_70ms,
            m.recall_70ms
        );
    }
}
