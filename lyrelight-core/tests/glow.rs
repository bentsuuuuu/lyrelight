use lyrelight_core::dsp::{beat_f_measure, DspConfig, DspEngine};
use lyrelight_core::glow::{
    display_matches_target, glow_module_allowed, glow_session_should_run, mocked_notch_for_screen,
    system_audio_checklist_row, visual_drive, DisplayTarget, DriveMode, GlowActivityInput,
    GlowSettings, GlowStyle, SystemAudioPermission, DEFAULT_GLOW_STYLE,
};
use lyrelight_core::now_playing::ChecklistTone;
use lyrelight_core::palette::{extract_palette_rgb8, lerp_palette, GlowPalette, PALETTE_CROSSFADE_MS};
use lyrelight_core::ring::SpscRingBuffer;

fn kick_track(sample_rate: u32, bpm: f32, seconds: f32, freq_start: f32) -> (Vec<f32>, Vec<f64>) {
    let n = (sample_rate as f32 * seconds) as usize;
    let mut samples = vec![0.0f32; n];
    let interval = 60.0 / bpm;
    let mut beats = Vec::new();
    let mut t = 0.4f32;
    while t < seconds - 0.2 {
        beats.push(t as f64);
        let start = (t * sample_rate as f32) as usize;
        let len = (sample_rate as f32 * 0.14) as usize;
        let mut phase = 0.0f32;
        for i in 0..len {
            if start + i >= n {
                break;
            }
            let ts = i as f32 / sample_rate as f32;
            let freq = freq_start + 85.0 * (-ts / 0.025).exp();
            phase += 2.0 * std::f32::consts::PI * freq / sample_rate as f32;
            samples[start + i] += 0.85 * (-ts / 0.09).exp() * phase.sin();
        }
        t += interval;
    }
    (samples, beats)
}

fn median_ibi(beats: &[f64]) -> f64 {
    assert!(beats.len() >= 2, "need at least two beats to score timing");
    let mut ibi: Vec<f64> = beats.windows(2).map(|pair| pair[1] - pair[0]).collect();
    ibi.sort_by(|a, b| a.partial_cmp(b).unwrap());
    ibi[ibi.len() / 2]
}

fn detect_beats(samples: &[f32], sample_rate: u32) -> Vec<f64> {
    let mut engine = DspEngine::new(DspConfig::default_for_sample_rate(sample_rate));
    let hop = engine.hop_size();
    let mut detected = Vec::new();
    let mut cursor = 0usize;
    while cursor < samples.len() {
        let end = (cursor + hop).min(samples.len());
        let (hops, frame) = engine.push_samples(&samples[cursor..end]);
        if hops > 0 && frame.beat_detected {
            let time = (end as f64) / sample_rate as f64;
            detected.push(time);
        }
        cursor = end;
    }
    detected
}

#[test]
fn default_glow_style_is_g1() {
    assert_eq!(DEFAULT_GLOW_STYLE, GlowStyle::G1Pulse);
    assert_eq!(GlowSettings::default().style, GlowStyle::G1Pulse);
}

#[test]
fn reduce_motion_forces_static_g1() {
    let mut settings = GlowSettings::default();
    settings.style = GlowStyle::G8Aurora;
    settings.reduce_motion = true;
    assert_eq!(settings.effective_style(), GlowStyle::G1Pulse);
    assert_eq!(settings.shader_id(), 4.0);
    let (beat, loud) = visual_drive(&settings, 0.9, 0.8, 1.2);
    assert!((beat - 0.28).abs() < 1e-5);
    assert!((loud - 0.45).abs() < 1e-5);
}

#[test]
fn denied_system_audio_keeps_glow_off() {
    assert!(!glow_module_allowed(SystemAudioPermission::Denied, true));
    assert!(!glow_session_should_run(GlowActivityInput {
        enabled: true,
        permission: SystemAudioPermission::Denied,
        track_playing: true,
        automation_denied: false,
    }));
    let row = system_audio_checklist_row(SystemAudioPermission::Denied);
    assert_eq!(row.tone, ChecklistTone::Red);
    assert!(row.detail.contains("Lyrics can still run"));
}

#[test]
fn denied_automation_does_not_block_glow() {
    assert!(glow_session_should_run(GlowActivityInput {
        enabled: true,
        permission: SystemAudioPermission::Allowed,
        track_playing: false,
        automation_denied: true,
    }));
}

#[test]
fn no_playing_track_stops_glow_when_playback_is_observable() {
    assert!(!glow_session_should_run(GlowActivityInput {
        enabled: true,
        permission: SystemAudioPermission::Allowed,
        track_playing: false,
        automation_denied: false,
    }));
}

#[test]
fn playing_track_starts_glow() {
    assert!(glow_session_should_run(GlowActivityInput {
        enabled: true,
        permission: SystemAudioPermission::Allowed,
        track_playing: true,
        automation_denied: false,
    }));
}

#[test]
fn display_targets_split_builtin_and_external() {
    assert!(display_matches_target(DisplayTarget::All, true));
    assert!(display_matches_target(DisplayTarget::BuiltIn, true));
    assert!(!display_matches_target(DisplayTarget::BuiltIn, false));
    assert!(display_matches_target(DisplayTarget::External, false));
    assert!(!display_matches_target(DisplayTarget::External, true));
}

#[test]
fn mocked_notch_stays_inside_the_top_edge() {
    let (w, h) = mocked_notch_for_screen(1440.0, 900.0);
    assert!(w >= 150.0 && w <= 204.0);
    assert_eq!(h, 36.0);
}

#[test]
fn settings_clamp_thickness_and_envelope() {
    let mut settings = GlowSettings::default();
    settings.thickness = 9.0;
    settings.glow = 0.01;
    settings.attack_ms = 0.0;
    settings.release_ms = 9_000.0;
    let clamped = settings.clamped();
    assert_eq!(clamped.thickness, 3.0);
    assert_eq!(clamped.glow, 0.15);
    assert_eq!(clamped.attack_ms, 1.0);
    assert_eq!(clamped.release_ms, 800.0);
}

#[test]
fn palette_extracts_two_colours_from_artwork() {
    let mut pixels = Vec::new();
    for _ in 0..64 {
        pixels.extend_from_slice(&[220, 40, 40]);
        pixels.extend_from_slice(&[40, 50, 210]);
    }
    let palette = extract_palette_rgb8(&pixels);
    assert_ne!(palette.color_a, palette.color_b);
    let mid = lerp_palette(GlowPalette::FALLBACK, palette, 0.5);
    assert!(mid.color_a[0] > 0.0);
    assert!((600..=1000).contains(&PALETTE_CROSSFADE_MS));
}

#[test]
fn empty_artwork_uses_fallback_palette() {
    assert_eq!(extract_palette_rgb8(&[]), GlowPalette::FALLBACK);
}

#[test]
fn ring_wraparound_and_drop_accounting() {
    let rb = SpscRingBuffer::new(256);
    let chunk: Vec<f32> = (0..200).map(|i| i as f32).collect();
    assert_eq!(rb.push_slice(&chunk, 1000), 200);
    assert_eq!(rb.push_slice(&chunk, 2000), 56);
    assert_eq!(rb.dropped(), 144);
    let mut out = [0.0f32; 256];
    let (n, ts) = rb.pop_slice(&mut out);
    assert_eq!(n, 256);
    assert_eq!(ts, 2000);
    assert_eq!(out[0], 0.0);
    assert_eq!(out[199], 199.0);
}

#[test]
fn two_audio_patterns_produce_different_beat_timing() {
    let sr = 48_000;
    let (slow, _) = kick_track(sr, 90.0, 6.0, 55.0);
    let (fast, _) = kick_track(sr, 140.0, 6.0, 55.0);
    let slow_beats = detect_beats(&slow, sr);
    let fast_beats = detect_beats(&fast, sr);
    let slow_ibi = median_ibi(&slow_beats);
    let fast_ibi = median_ibi(&fast_beats);
    assert!(
        (slow_ibi - 60.0 / 90.0).abs() < 0.04,
        "90 BPM pattern should keep ~667 ms spacing, got {slow_ibi}"
    );
    assert!(
        (fast_ibi - 60.0 / 140.0).abs() < 0.04,
        "140 BPM pattern should keep ~429 ms spacing, got {fast_ibi}"
    );
    assert!(
        (slow_ibi - fast_ibi).abs() > 0.15,
        "two patterns must not collapse to the same beat clock ({slow_ibi} vs {fast_ibi})"
    );
}

#[test]
fn g1_beat_drive_follows_the_envelope_not_the_wall_clock() {
    let settings = GlowSettings::default();
    let (quiet, _) = visual_drive(&settings, 0.18, 0.22, 1.0);
    let (loud, _) = visual_drive(&settings, 0.91, 0.22, 1.0);
    let (later, _) = visual_drive(&settings, 0.91, 0.22, 9.5);
    assert!((quiet - 0.18).abs() < 1e-5);
    assert!((loud - 0.91).abs() < 1e-5);
    assert_eq!(loud, later, "G1 must not pulse from wall-clock time");
}

#[test]
fn bass_kick_track_meets_f_measure() {
    let sr = 48_000;
    let (samples, truth) = kick_track(sr, 120.0, 8.0, 55.0);
    let detected = detect_beats(&samples, sr);
    let f1 = beat_f_measure(&truth, &detected, 0.07);
    assert!(
        f1 >= 0.7,
        "bass-driven F1 {f1} on {} truth / {} detected",
        truth.len(),
        detected.len()
    );
}

#[test]
fn no_bass_track_uses_mid_band_fallback() {
    let sr = 48_000;
    let (samples, truth) = kick_track(sr, 110.0, 8.0, 420.0);
    let mut engine = DspEngine::new(DspConfig::default_for_sample_rate(sr));
    let hop = engine.hop_size();
    let mut detected = Vec::new();
    let mut saw_fallback = false;
    let mut cursor = 0usize;
    while cursor < samples.len() {
        let end = (cursor + hop).min(samples.len());
        let (hops, frame) = engine.push_samples(&samples[cursor..end]);
        if hops > 0 {
            saw_fallback |= frame.used_mid_fallback;
            if frame.beat_detected {
                detected.push(end as f64 / sr as f64);
            }
        }
        cursor = end;
    }
    let f1 = beat_f_measure(&truth, &detected, 0.07);
    assert!(saw_fallback, "acoustic track should engage mid-band fallback");
    assert!(
        f1 >= 0.7,
        "no-bass F1 {f1} on {} truth / {} detected",
        truth.len(),
        detected.len()
    );
}

#[test]
fn attack_release_change_alters_envelope_decay() {
    let sr = 48_000u32;
    let (samples, _) = kick_track(sr, 120.0, 2.0, 55.0);
    let mut fast = DspEngine::new(DspConfig::default_for_sample_rate(sr));
    fast.set_attack_release(5.0, 40.0);
    let mut slow = DspEngine::new(DspConfig::default_for_sample_rate(sr));
    slow.set_attack_release(5.0, 400.0);
    let hop = fast.hop_size();
    let mut cursor = 0usize;
    let mut fast_tail = 0.0;
    let mut slow_tail = 0.0;
    while cursor < samples.len() {
        let end = (cursor + hop).min(samples.len());
        let (_, a) = fast.push_samples(&samples[cursor..end]);
        let (_, b) = slow.push_samples(&samples[cursor..end]);
        if end as f32 / sr as f32 > 0.7 {
            fast_tail = a.envelope;
            slow_tail = b.envelope;
        }
        cursor = end;
    }
    assert!(
        slow_tail >= fast_tail,
        "slower release should hold the envelope longer ({slow_tail} vs {fast_tail})"
    );
}

#[test]
fn silence_marks_dsp_idle() {
    let mut engine = DspEngine::new(DspConfig::default_for_sample_rate(48_000));
    let silence = vec![0.0f32; 48_000];
    let (_, frame) = engine.push_samples(&silence);
    assert!(frame.is_silent);
    assert_eq!(frame.envelope, 0.0);
}

#[test]
fn steady_drive_ignores_the_beat_envelope() {
    let mut settings = GlowSettings::default();
    settings.drive = DriveMode::Steady;
    let (beat, _) = visual_drive(&settings, 0.95, 0.9, 0.0);
    assert!((beat - 0.32).abs() < 1e-5);
}

#[test]
fn f_measure_helper_scores_perfect_and_empty() {
    assert_eq!(beat_f_measure(&[1.0, 2.0], &[1.01, 2.02], 0.07), 1.0);
    assert_eq!(beat_f_measure(&[1.0], &[], 0.07), 0.0);
}

#[test]
fn glow_style_names_and_shader_ids_cover_the_v1_set() {
    assert_eq!(GlowStyle::G1Pulse.display_name(), "G1 Pulse");
    assert_eq!(GlowStyle::G3FlowTrace.display_name(), "G3 Flow trace");
    assert_eq!(GlowStyle::G7Breathing.display_name(), "G7 Breathing");
    assert_eq!(GlowStyle::G8Aurora.display_name(), "G8 Aurora");
    assert_eq!(GlowStyle::G1Pulse.shader_id(), 0.0);
    assert_eq!(GlowStyle::G3FlowTrace.shader_id(), 1.0);
    assert_eq!(GlowStyle::G7Breathing.shader_id(), 2.0);
    assert_eq!(GlowStyle::G8Aurora.shader_id(), 3.0);
}

#[test]
fn unknown_system_audio_is_amber_and_does_not_block_a_prompt() {
    let row = system_audio_checklist_row(SystemAudioPermission::Unknown);
    assert_eq!(row.tone, ChecklistTone::Amber);
    assert!(glow_module_allowed(SystemAudioPermission::Unknown, true));
    assert!(!glow_module_allowed(SystemAudioPermission::Allowed, false));
}

#[test]
fn high_sample_rate_rebuilds_fft_windows() {
    let cfg = lyrelight_core::dsp::DspConfig::default_for_sample_rate(96_000);
    assert_eq!(cfg.fft_size, 4096);
    assert_eq!(cfg.hop_size, 512);
}

#[test]
fn ring_capacity_and_available_track_the_spsc_buffer() {
    let rb = SpscRingBuffer::new(100);
    assert_eq!(rb.capacity(), 256);
    assert_eq!(rb.available(), 0);
    let chunk = [0.1f32; 8];
    assert_eq!(rb.push_slice(&chunk, 42), 8);
    assert_eq!(rb.available(), 8);
    assert_eq!(rb.total_pushed(), 8);
}
