use std::env;
use std::path::PathBuf;
use std::time::Instant;

use lyrelight_s3_core::model::{PlaybackUpdate, ResyncReason, TrackQuery};
use lyrelight_s3_core::sync::SyncEngine;
use lyrelight_s3_core::LyricsCoordinator;

struct Lcg(u64);

impl Lcg {
    fn new(seed: u64) -> Self {
        Self(seed)
    }

    fn next_f64(&mut self) -> f64 {
        self.0 = self.0.wrapping_mul(6364136223846793005).wrapping_add(1442695040888963407);
        ((self.0 >> 11) as f64) / ((1u64 << 53) as f64)
    }

    fn range(&mut self, lo: f64, hi: f64) -> f64 {
        lo + (hi - lo) * self.next_f64()
    }
}

fn percentile(sorted: &[f64], p: f64) -> f64 {
    if sorted.is_empty() {
        return 0.0;
    }
    let idx = ((sorted.len() - 1) as f64 * p).round() as usize;
    sorted[idx.min(sorted.len() - 1)]
}

fn main() {
    let args: Vec<String> = env::args().collect();
    let skip_network = args.iter().any(|a| a == "--offline");

    let fixtures_dir = args
        .windows(2)
        .find(|w| w[0] == "--fixtures")
        .map(|w| PathBuf::from(&w[1]))
        .unwrap_or_else(|| PathBuf::from("../fixtures"));

    let cache_dir = env::temp_dir().join("lyrelight-s3-bench-cache");
    let coordinator = LyricsCoordinator::new(
        Some(fixtures_dir.to_string_lossy().into_owned()),
        cache_dir.to_string_lossy().into_owned(),
    )
    .expect("create coordinator");
    coordinator.clear_all_caches().expect("clear cache");

    println!("=== Lyrelight Spike S3 Rust Core Benchmark ===");
    println!("Fixtures dir: {}", fixtures_dir.display());
    println!("Cache dir:    {}", cache_dir.display());
    println!();

    // ------------------------------------------------------------------
    // 1. PF-06: Local LRC/ELRC, LRCLIB Network (cold & warm), Disk & RAM Cache
    // ------------------------------------------------------------------
    println!("--- 1. PF-06: Time Until Lyrics Appear (Local / Network / Cache) ---");

    let local_queries = vec![
        TrackQuery {
            artist: "Daft Punk".into(),
            title: "Get Lucky".into(),
            album: Some("Random Access Memories".into()),
            duration_ms: Some(248_000),
        },
        TrackQuery {
            artist: "Lyrelight".into(),
            title: "Neon Edge".into(),
            album: None,
            duration_ms: Some(36_000),
        },
        TrackQuery {
            artist: "Coldplay".into(),
            title: "Yellow".into(),
            album: Some("Parachutes".into()),
            duration_ms: Some(267_000),
        },
    ];

    let mut local_times_ms = Vec::new();
    let mut elrc_doc = None;
    for q in &local_queries {
        match coordinator.fetch_from_local_only(q.clone()) {
            Ok(res) => {
                let ms = res.elapsed_us as f64 / 1000.0;
                local_times_ms.push(ms);
                println!(
                    "  [LOCAL]   {:30} -> {:.3} ms | timing={:?} lines={}",
                    format!("{} - {}", q.artist, q.title),
                    ms,
                    res.document.timing_kind,
                    res.document.lines.len()
                );
                if elrc_doc.is_none() {
                    elrc_doc = Some(res.document);
                }
            }
            Err(e) => println!("  [LOCAL]   {} - {} -> ERR: {e}", q.artist, q.title),
        }
    }

    let network_queries = vec![
        TrackQuery {
            artist: "Coldplay".into(),
            title: "Yellow".into(),
            album: None,
            duration_ms: Some(267_000),
        },
        TrackQuery {
            artist: "The Weeknd".into(),
            title: "Blinding Lights".into(),
            album: None,
            duration_ms: Some(200_000),
        },
        TrackQuery {
            artist: "Daft Punk".into(),
            title: "Get Lucky".into(),
            album: None,
            duration_ms: Some(248_000),
        },
        TrackQuery {
            artist: "Jeff Satur".into(),
            title: "ลืมไปแล้วว่าลืมยังไง".into(),
            album: None,
            duration_ms: Some(262_000),
        },
        TrackQuery {
            artist: "Tilly Birds".into(),
            title: "คิด(แต่ไม่)ถึง".into(),
            album: None,
            duration_ms: Some(274_000),
        },
    ];

    if !skip_network {
        let mut net_times_ms = Vec::new();
        for (idx, q) in network_queries.iter().enumerate() {
            match coordinator.fetch_from_lrclib_uncached(q.clone()) {
                Ok(res) => {
                    let ms = res.elapsed_us as f64 / 1000.0;
                    net_times_ms.push(ms);
                    let tag = if idx == 0 { "NET-COLD" } else { "NET-WARM" };
                    println!(
                        "  [{tag}] {:30} -> {:7.2} ms | timing={:?} lines={}",
                        format!("{} - {}", q.artist, q.title),
                        ms,
                        res.document.timing_kind,
                        res.document.lines.len()
                    );
                }
                Err(e) => println!("  [NET]     {} - {} -> ERR: {e}", q.artist, q.title),
            }
        }

        if !net_times_ms.is_empty() {
            let mut sorted = net_times_ms.clone();
            sorted.sort_by(|a, b| a.total_cmp(b));
            println!(
                "  Summary LRCLIB Network (n={}): p50={:.2} ms | p95={:.2} ms | max={:.2} ms (cold={:.2} ms)",
                sorted.len(),
                percentile(&sorted, 0.50),
                percentile(&sorted, 0.95),
                *sorted.last().unwrap(),
                net_times_ms[0]
            );
        }

        // Measure Disk Cache hits (clear memory cache before every lookup)
        let mut disk_times_ms = Vec::new();
        for _ in 0..5 {
            for q in &network_queries {
                coordinator.clear_memory_cache();
                if let Ok(res) = coordinator.fetch_from_cache_only(q.clone()) {
                    disk_times_ms.push(res.elapsed_us as f64 / 1000.0);
                }
            }
        }
        disk_times_ms.sort_by(|a, b| a.total_cmp(b));
        if !disk_times_ms.is_empty() {
            println!(
                "  Summary Disk Cache     (n={}): p50={:.3} ms | p95={:.3} ms | max={:.3} ms",
                disk_times_ms.len(),
                percentile(&disk_times_ms, 0.50),
                percentile(&disk_times_ms, 0.95),
                *disk_times_ms.last().unwrap()
            );
        }

        // Measure Memory Cache hits
        let mut mem_times_ms = Vec::new();
        for _ in 0..20 {
            for q in &network_queries {
                if let Ok(res) = coordinator.fetch_from_cache_only(q.clone()) {
                    mem_times_ms.push(res.elapsed_us as f64 / 1000.0);
                }
            }
        }
        mem_times_ms.sort_by(|a, b| a.total_cmp(b));
        if !mem_times_ms.is_empty() {
            println!(
                "  Summary Memory Cache   (n={}): p50={:.4} ms | p95={:.4} ms | max={:.4} ms",
                mem_times_ms.len(),
                percentile(&mem_times_ms, 0.50),
                percentile(&mem_times_ms, 0.95),
                *mem_times_ms.last().unwrap()
            );
        }
    } else {
        println!("  (Network skipped via --offline)");
    }

    println!();

    // ------------------------------------------------------------------
    // 2. PF-04: Word-Sync Error p95 (500 ms vs 1000 ms polling + jitter + drift)
    // ------------------------------------------------------------------
    println!("--- 2. PF-04: Word-Sync Error & Binary-Search Performance ---");
    let doc = elrc_doc.expect("at least one local ELRC fixture must load");

    for &(poll_ms, jitter_ms, label) in &[
        (500.0, 5.0, "500ms poll, +/-5ms IPC jitter (typical ScriptingBridge)"),
        (500.0, 15.0, "500ms poll, +/-15ms IPC jitter (loaded system)"),
        (1000.0, 5.0, "1000ms poll, +/-5ms IPC jitter (typical ScriptingBridge)"),
        (1000.0, 15.0, "1000ms poll, +/-15ms IPC jitter (loaded system)"),
    ] {
        let engine = SyncEngine::new();
        engine.load_document(doc.clone());
        let mut rng = Lcg::new(0x5EED_CAFE_1234_5678);

        // Simulate 33 seconds of playback sampled at 60 Hz (16.667 ms frame cadence),
        // with +0.015% true-vs-host clock drift and randomized ScriptingBridge IPC jitter.
        let frame_ms = 1000.0 / 60.0;
        let total_ms = 33_000.0;
        let clock_drift_factor = 1.00015;
        let mut next_poll_ms = 0.0;
        let base_mono_ns: u64 = 1_000_000_000_000;

        let mut pos_errors: Vec<f64> = Vec::new();
        let mut query_us_samples: Vec<f64> = Vec::new();

        let mut t_ms = 0.0;
        while t_ms <= total_ms {
            let now_ns = base_mono_ns + (t_ms * 1_000_000.0) as u64;
            let true_pos_ms = t_ms * clock_drift_factor;

            if t_ms >= next_poll_ms {
                // Midpoint-compensated IPC measurement noise
                let noise = rng.range(-jitter_ms, jitter_ms);
                engine.update_playback(PlaybackUpdate {
                    position_ms: (true_pos_ms + noise).max(0.0),
                    is_playing: true,
                    observed_monotonic_ns: now_ns,
                    playback_rate: 1.0,
                });
                next_poll_ms += poll_ms;
            }

            let q_start = Instant::now();
            let snap = engine.query_at(now_ns);
            query_us_samples.push(q_start.elapsed().as_nanos() as f64 / 1000.0);

            pos_errors.push((snap.position_ms - true_pos_ms).abs());
            t_ms += frame_ms;
        }

        pos_errors.sort_by(|a, b| a.total_cmp(b));
        query_us_samples.sort_by(|a, b| a.total_cmp(b));

        println!("  Scenario: {label}");
        println!(
            "    Word-sync error (n={}): p50={:.2} ms | p95={:.2} ms | p99={:.2} ms | max={:.2} ms",
            pos_errors.len(),
            percentile(&pos_errors, 0.50),
            percentile(&pos_errors, 0.95),
            percentile(&pos_errors, 0.99),
            *pos_errors.last().unwrap()
        );
        println!(
            "    Binary-search query_at:  p50={:.2} us | p95={:.2} us | max={:.2} us",
            percentile(&query_us_samples, 0.50),
            percentile(&query_us_samples, 0.95),
            *query_us_samples.last().unwrap()
        );
    }

    println!();

    // ------------------------------------------------------------------
    // 3. FR-PB-06: Resync after Seek, Pause, and Resume
    // ------------------------------------------------------------------
    println!("--- 3. FR-PB-06: Resync After Seek, Pause & Resume ---");

    for &poll_ms in &[500.0_f64, 1000.0_f64] {
        let engine = SyncEngine::new();
        engine.load_document(doc.clone());
        let mut rng = Lcg::new(0xBEEF_0001 + poll_ms as u64);

        let base_ns: u64 = 5_000_000_000_000;
        engine.update_playback(PlaybackUpdate {
            position_ms: 2_000.0,
            is_playing: true,
            observed_monotonic_ns: base_ns,
            playback_rate: 1.0,
        });

        let mut seek_detect_ms = Vec::new();
        let mut seek_residual_err_ms = Vec::new();
        let mut pause_detect_ms = Vec::new();
        let mut resume_detect_ms = Vec::new();
        let mut engine_us = Vec::new();

        let mut sim_mono_ms = 0.0;
        let mut true_pos_ms = 2_000.0;

        for step in 0..30 {
            // Advance 2 polls cleanly
            sim_mono_ms += poll_ms;
            true_pos_ms += poll_ms;
            let poll_ns = base_ns + (sim_mono_ms * 1_000_000.0) as u64;
            engine.update_playback(PlaybackUpdate {
                position_ms: true_pos_ms,
                is_playing: true,
                observed_monotonic_ns: poll_ns,
                playback_rate: 1.0,
            });

            // Random event occurs at uniform offset within the next poll interval
            let offset_in_poll = rng.range(0.0, poll_ms);
            let wait_until_next_poll = poll_ms - offset_in_poll;
            sim_mono_ms += poll_ms;
            let next_poll_ns = base_ns + (sim_mono_ms * 1_000_000.0) as u64;

            match step % 3 {
                0 => {
                    // Seek forward or backward by 5-15 seconds
                    let jump = if step % 2 == 0 { 11_500.0 } else { -8_500.0 };
                    true_pos_ms = (true_pos_ms + offset_in_poll + jump).clamp(500.0, 31_000.0)
                        + wait_until_next_poll;
                    let rep = engine.update_playback(PlaybackUpdate {
                        position_ms: true_pos_ms,
                        is_playing: true,
                        observed_monotonic_ns: next_poll_ns,
                        playback_rate: 1.0,
                    });
                    assert_eq!(rep.reason, ResyncReason::Seek);
                    let snap = engine.query_at(next_poll_ns);
                    seek_detect_ms.push(wait_until_next_poll);
                    seek_residual_err_ms.push((snap.position_ms - true_pos_ms).abs());
                    engine_us.push(rep.processing_us as f64);
                }
                1 => {
                    // Pause at event time
                    let paused_pos = true_pos_ms + offset_in_poll;
                    let rep = engine.update_playback(PlaybackUpdate {
                        position_ms: paused_pos,
                        is_playing: false,
                        observed_monotonic_ns: next_poll_ns,
                        playback_rate: 1.0,
                    });
                    assert_eq!(rep.reason, ResyncReason::Pause);
                    pause_detect_ms.push(wait_until_next_poll);
                    engine_us.push(rep.processing_us as f64);

                    // Resume on following cycle
                    let resume_offset = rng.range(0.0, poll_ms);
                    let resume_wait = poll_ms - resume_offset;
                    sim_mono_ms += poll_ms;
                    let resume_poll_ns = base_ns + (sim_mono_ms * 1_000_000.0) as u64;
                    true_pos_ms = paused_pos + resume_wait;
                    let rep2 = engine.update_playback(PlaybackUpdate {
                        position_ms: true_pos_ms,
                        is_playing: true,
                        observed_monotonic_ns: resume_poll_ns,
                        playback_rate: 1.0,
                    });
                    assert_eq!(rep2.reason, ResyncReason::Resume);
                    resume_detect_ms.push(resume_wait);
                    engine_us.push(rep2.processing_us as f64);
                }
                _ => {
                    // Backward seek to start of song
                    true_pos_ms = 600.0 + wait_until_next_poll;
                    let rep = engine.update_playback(PlaybackUpdate {
                        position_ms: true_pos_ms,
                        is_playing: true,
                        observed_monotonic_ns: next_poll_ns,
                        playback_rate: 1.0,
                    });
                    assert_eq!(rep.reason, ResyncReason::Seek);
                    let snap = engine.query_at(next_poll_ns);
                    seek_detect_ms.push(wait_until_next_poll);
                    seek_residual_err_ms.push((snap.position_ms - true_pos_ms).abs());
                    engine_us.push(rep.processing_us as f64);
                }
            }
        }

        seek_detect_ms.sort_by(|a, b| a.total_cmp(b));
        seek_residual_err_ms.sort_by(|a, b| a.total_cmp(b));
        pause_detect_ms.sort_by(|a, b| a.total_cmp(b));
        resume_detect_ms.sort_by(|a, b| a.total_cmp(b));
        engine_us.sort_by(|a, b| a.total_cmp(b));

        println!("  Poll interval = {:.0} ms:", poll_ms);
        println!(
            "    Seek   detect-to-snap: p50={:.1} ms | p95={:.1} ms | max={:.1} ms | post-snap err max={:.3} ms",
            percentile(&seek_detect_ms, 0.50),
            percentile(&seek_detect_ms, 0.95),
            *seek_detect_ms.last().unwrap(),
            *seek_residual_err_ms.last().unwrap()
        );
        println!(
            "    Pause  detect-to-snap: p50={:.1} ms | p95={:.1} ms | max={:.1} ms",
            percentile(&pause_detect_ms, 0.50),
            percentile(&pause_detect_ms, 0.95),
            *pause_detect_ms.last().unwrap()
        );
        println!(
            "    Resume detect-to-snap: p50={:.1} ms | p95={:.1} ms | max={:.1} ms",
            percentile(&resume_detect_ms, 0.50),
            percentile(&resume_detect_ms, 0.95),
            *resume_detect_ms.last().unwrap()
        );
        println!(
            "    Rust engine update_playback: p50={:.1} us | p95={:.1} us | max={:.1} us",
            percentile(&engine_us, 0.50),
            percentile(&engine_us, 0.95),
            *engine_us.last().unwrap()
        );
    }
}
