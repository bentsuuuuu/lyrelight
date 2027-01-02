use lyrelight_ffi::{
    default_glow_settings, glow_module_allowed, glow_session_should_run, glow_shader_id,
    palette_crossfade_ms, system_audio_checklist_row, GlowStyle, SystemAudioPermission,
};

#[test]
fn ffi_default_glow_style_is_g1() {
    let settings = default_glow_settings();
    assert_eq!(settings.style, GlowStyle::G1Pulse);
    assert_eq!(glow_shader_id(settings), 0.0);
}

#[test]
fn ffi_denied_system_audio_keeps_glow_off_lyrics_copy_stays() {
    assert!(!glow_module_allowed(SystemAudioPermission::Denied, true));
    assert!(!glow_session_should_run(
        true,
        SystemAudioPermission::Denied,
        true,
        false
    ));
    let row = system_audio_checklist_row(SystemAudioPermission::Denied);
    assert!(row.detail.contains("Lyrics can still run"));
}

#[test]
fn ffi_denied_automation_does_not_block_glow() {
    assert!(glow_session_should_run(
        true,
        SystemAudioPermission::Allowed,
        false,
        true
    ));
}

#[test]
fn ffi_palette_crossfade_is_in_spec() {
    let ms = palette_crossfade_ms();
    assert!((600..=1000).contains(&ms));
}
