use std::env;
use std::f32::consts::PI;
use std::path::PathBuf;
use std::time::Instant;

use assert_no_alloc::assert_no_alloc;
use lyrelight_s1_dsp::dsp::{DspEngine, LyreDspConfig};
use lyrelight_s1_dsp::eval::{
    build_builtin_dataset, evaluate_track, load_beats_file, load_wav_mono, LabelledTrack,
};
use lyrelight_s1_dsp::ring_buffer::SpscRingBuffer;

fn percentile(sorted: &[f64], pct: f64) -> f64 {
    if sorted.is_empty() {
        return 0.0;
    }
    let idx = ((pct / 100.0) * (sorted.len() - 1) as f64).round() as usize;
    sorted[idx.min(sorted.len() - 1)]
}

fn run_impulse_latency_and_cpu_bench(sample_rate: u32, cfg: LyreDspConfig) {
    println!("=== 1. DSP Algorithmic Latency, Compute Time & Real-Time Safety (assert_no_alloc) ===");
    let rb = SpscRingBuffer::new(16_384);
    let mut engine = DspEngine::new(cfg);
    let (b_start, b_end) = engine.bass_bin_range();
    let bin_hz = cfg.sample_rate as f32 / cfg.fft_size as f32;
    println!(
        "Config: sr={} Hz, window={} ({:.2} ms), fft={} (bin={:.2} Hz), hop={} ({:.2} ms, {:.1} fps), bass_bins={}..={} ({:.1}-{:.1} Hz)",
        cfg.sample_rate,
        cfg.window_size,
        cfg.window_size as f64 * 1000.0 / cfg.sample_rate as f64,
        cfg.fft_size,
        bin_hz,
        cfg.hop_size,
        cfg.hop_size as f64 * 1000.0 / cfg.sample_rate as f64,
        cfg.sample_rate as f64 / cfg.hop_size as f64,
        b_start,
        b_end,
        b_start as f32 * bin_hz,
        b_end as f32 * bin_hz,
    );

    // Synthesize 20 isolated 80 Hz kick impulses spaced 1.0 s apart to measure exact DSP onset latency.
    let dur_s = 22.0f64;
    let total_samples = (dur_s * sample_rate as f64) as usize;
    let mut signal = vec![0.0f32; total_samples];
    let mut impulse_times_ms = Vec::new();

    for k in 0..20 {
        let t0_s = 1.0 + k as f64 * 1.0;
        impulse_times_ms.push(t0_s * 1000.0);
        let start = (t0_s * sample_rate as f64) as usize;
        let dur = (sample_rate as f32 * 0.14) as usize;
        let mut phase = 0.0f32;
        for i in 0..dur {
            if start + i >= signal.len() {
                break;
            }
            let t = i as f32 / sample_rate as f32;
            let freq = 55.0 + 85.0 * (-t / 0.025).exp();
            phase += 2.0 * PI * freq / sample_rate as f32;
            signal[start + i] += 0.85 * (-t / 0.09).exp() * phase.sin();
        }
    }

    let hop_ms = engine.config().hop_size as f64 * 1000.0 / sample_rate as f64;
    let max_hops = total_samples / engine.config().hop_size as usize + 16;
    let mut env_cross_latencies_ms = Vec::with_capacity(impulse_times_ms.len() + 4);
    let mut env_peak_latencies_ms = Vec::with_capacity(impulse_times_ms.len() + 4);
    let mut beat_trigger_latencies_ms = Vec::with_capacity(impulse_times_ms.len() + 4);
    let mut hop_compute_us = Vec::with_capacity(max_hops);

    let mut cur_imp_idx = 0usize;
    let mut seen_cross = false;
    let mut seen_beat = false;
    let mut best_env = 0.0f32;
    let mut best_env_ms = 0.0f64;

    let alloc_before = assert_no_alloc::violation_count();
    let wall_start = Instant::now();

    for (chunk_idx, chunk) in signal.chunks(256).enumerate() {
        let host_ns = (chunk_idx as u64) * 5_333_333;
        assert_no_alloc(|| {
            let written = rb.push_slice(chunk, host_ns);
            debug_assert_eq!(written, chunk.len());

            let mut pop_buf = [0.0f32; 256];
            let (read, _ts) = rb.pop_slice(&mut pop_buf);
            engine.push_samples_with_cb(&pop_buf[..read], |res| {
                hop_compute_us.push(res.process_time_ns as f64 / 1000.0);
                let frame_time_ms = res.frame_index as f64 * hop_ms;

                // Advance impulse window
                while cur_imp_idx + 1 < impulse_times_ms.len()
                    && frame_time_ms >= impulse_times_ms[cur_imp_idx + 1]
                {
                    if best_env > 0.2 {
                        env_peak_latencies_ms.push(best_env_ms - impulse_times_ms[cur_imp_idx]);
                    }
                    cur_imp_idx += 1;
                    seen_cross = false;
                    seen_beat = false;
                    best_env = 0.0;
                    best_env_ms = 0.0;
                }

                let imp_t = impulse_times_ms[cur_imp_idx];
                if frame_time_ms >= imp_t && frame_time_ms < imp_t + 250.0 {
                    if !seen_cross && res.envelope >= 0.45 {
                        env_cross_latencies_ms.push(frame_time_ms - imp_t);
                        seen_cross = true;
                    }
                    if res.envelope > best_env {
                        best_env = res.envelope;
                        best_env_ms = frame_time_ms;
                    }
                    if !seen_beat && res.beat_detected != 0 {
                        beat_trigger_latencies_ms.push(frame_time_ms - imp_t);
                        seen_beat = true;
                    }
                }
            });
        });
    }
    if best_env > 0.2 && cur_imp_idx < impulse_times_ms.len() {
        env_peak_latencies_ms.push(best_env_ms - impulse_times_ms[cur_imp_idx]);
    }

    let wall_elapsed = wall_start.elapsed();
    let alloc_violations = assert_no_alloc::violation_count() - alloc_before;

    hop_compute_us.sort_by(|a, b| a.total_cmp(b));
    env_cross_latencies_ms.sort_by(|a, b| a.total_cmp(b));
    env_peak_latencies_ms.sort_by(|a, b| a.total_cmp(b));
    beat_trigger_latencies_ms.sort_by(|a, b| a.total_cmp(b));

    let implied_cpu_pct = (wall_elapsed.as_secs_f64() / dur_s) * 100.0;
    let avg_hop_us = hop_compute_us.iter().sum::<f64>() / hop_compute_us.len().max(1) as f64;

    println!(
        "RT safety (assert_no_alloc, PF-08): violations={} ({}) over {} hops",
        alloc_violations,
        if alloc_violations == 0 { "PASS" } else { "FAIL" },
        hop_compute_us.len()
    );
    println!(
        "DSP compute per hop: mean={:.2} us, p50={:.2} us, p95={:.2} us, p99={:.2} us, max={:.2} us",
        avg_hop_us,
        percentile(&hop_compute_us, 50.0),
        percentile(&hop_compute_us, 95.0),
        percentile(&hop_compute_us, 99.0),
        hop_compute_us.last().copied().unwrap_or(0.0)
    );
    println!(
        "DSP + RingBuffer throughput: processed {:.1}s of 48kHz audio in {:.2} ms => {:.3}% single-core CPU",
        dur_s,
        wall_elapsed.as_secs_f64() * 1000.0,
        implied_cpu_pct
    );
    println!(
        "Algorithmic DSP impulse latency (excludes Core Audio tap buffer):"
    );
    println!(
        "  Envelope >= 0.45 crossing: p50={:.2} ms, p95={:.2} ms (n={})",
        percentile(&env_cross_latencies_ms, 50.0),
        percentile(&env_cross_latencies_ms, 95.0),
        env_cross_latencies_ms.len()
    );
    println!(
        "  Envelope peak:             p50={:.2} ms, p95={:.2} ms (n={})",
        percentile(&env_peak_latencies_ms, 50.0),
        percentile(&env_peak_latencies_ms, 95.0),
        env_peak_latencies_ms.len()
    );
    println!(
        "  Discrete beat trigger:     p50={:.2} ms, p95={:.2} ms (n={})",
        percentile(&beat_trigger_latencies_ms, 50.0),
        percentile(&beat_trigger_latencies_ms, 95.0),
        beat_trigger_latencies_ms.len()
    );

    // Negative check: verify assert_no_alloc is actually armed in this build!
    let neg_before = assert_no_alloc::violation_count();
    assert_no_alloc(|| {
        let probe: Vec<u8> = Vec::with_capacity(32);
        std::hint::black_box(&probe);
    });
    let neg_caught = assert_no_alloc::violation_count() - neg_before;
    println!(
        "assert_no_alloc self-check (intentional alloc caught): {} ({})",
        neg_caught,
        if neg_caught > 0 { "ARMED" } else { "DISARMED!" }
    );
    println!();
}

fn run_beat_f_measure_eval(cfg: LyreDspConfig, external: Option<(PathBuf, PathBuf)>) {
    println!("=== 2. Beat F-Measure Evaluation (MIREX +-70ms & +-50ms) ===");

    let mut tracks = build_builtin_dataset(cfg.sample_rate);
    if let Some((wav_path, beats_path)) = external {
        match (load_wav_mono(&wav_path), load_beats_file(&beats_path)) {
            (Ok((sr, samples)), Ok(beat_times_s)) => {
                let name = wav_path
                    .file_stem()
                    .and_then(|s| s.to_str())
                    .unwrap_or("external")
                    .to_string();
                tracks.push(LabelledTrack {
                    name,
                    category: "external".into(),
                    sample_rate: sr,
                    samples,
                    beat_times_s,
                });
            }
            (Err(e), _) => eprintln!("Failed to load WAV: {e}"),
            (_, Err(e)) => eprintln!("Failed to load beats file: {e}"),
        }
    }

    println!(
        "{:<36} {:<16} {:>4} {:>4} {:>4} {:>6} {:>6} {:>7} {:>7} {:>8}",
        "Track", "Category", "GT", "Det", "TP", "Prec", "Rec", "F1@70", "F1@50", "OffsetMs"
    );
    println!("{}", "-".repeat(108));

    let mut all_f70 = Vec::new();
    let mut bass_f70 = Vec::new();
    let mut bass_f50 = Vec::new();
    let mut stress_f70 = Vec::new();

    for track in &tracks {
        let m = evaluate_track(track, cfg);
        println!(
            "{:<36} {:<16} {:>4} {:>4} {:>4} {:>6.3} {:>6.3} {:>7.3} {:>7.3} {:>+7.1}ms",
            m.track_name,
            m.category,
            m.gt_beats,
            m.detected_beats,
            m.tp_70ms,
            m.precision_70ms,
            m.recall_70ms,
            m.f_measure_70ms,
            m.f_measure_50ms,
            m.mean_signed_offset_ms
        );
        all_f70.push(m.f_measure_70ms);
        if m.category == "bass-driven" {
            bass_f70.push(m.f_measure_70ms);
            bass_f50.push(m.f_measure_50ms);
        } else if m.category == "srs-stress-edge" {
            stress_f70.push(m.f_measure_70ms);
        }
    }

    let mean = |xs: &[f64]| {
        if xs.is_empty() {
            0.0
        } else {
            xs.iter().sum::<f64>() / xs.len() as f64
        }
    };

    println!("{}", "-".repeat(108));
    println!(
        "Macro F-measure (bass-driven tracks, n={}):  F1@70ms = {:.3}, F1@50ms = {:.3}",
        bass_f70.len(),
        mean(&bass_f70),
        mean(&bass_f50)
    );
    println!(
        "Macro F-measure (SRS stress edges, n={}):    F1@70ms = {:.3}",
        stress_f70.len(),
        mean(&stress_f70)
    );
    println!(
        "Macro F-measure (all tracks, n={}):         F1@70ms = {:.3}",
        all_f70.len(),
        mean(&all_f70)
    );
}

fn main() {
    let args: Vec<String> = env::args().collect();
    let mut wav_path: Option<PathBuf> = None;
    let mut beats_path: Option<PathBuf> = None;
    let mut window_size: Option<u32> = None;
    let mut fft_size: Option<u32> = None;
    let mut hop_size: Option<u32> = None;

    let mut i = 1;
    while i < args.len() {
        match args[i].as_str() {
            "--wav" if i + 1 < args.len() => {
                wav_path = Some(PathBuf::from(&args[i + 1]));
                i += 2;
            }
            "--beats" if i + 1 < args.len() => {
                beats_path = Some(PathBuf::from(&args[i + 1]));
                i += 2;
            }
            "--window" if i + 1 < args.len() => {
                window_size = args[i + 1].parse().ok();
                i += 2;
            }
            "--fft" if i + 1 < args.len() => {
                fft_size = args[i + 1].parse().ok();
                i += 2;
            }
            "--hop" if i + 1 < args.len() => {
                hop_size = args[i + 1].parse().ok();
                i += 2;
            }
            _ => i += 1,
        }
    }

    let mut cfg = LyreDspConfig::default_for_sample_rate(48_000);
    if let Some(w) = window_size {
        cfg.window_size = w;
    }
    if let Some(f) = fft_size {
        cfg.fft_size = f;
    }
    if let Some(h) = hop_size {
        cfg.hop_size = h;
    }

    run_impulse_latency_and_cpu_bench(48_000, cfg);
    let ext = wav_path.zip(beats_path);
    run_beat_f_measure_eval(cfg, ext);
}
