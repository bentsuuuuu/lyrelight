//! UniFFI scaffolding and C ABI for the Lyrelight macOS shell.
//!
//! The app links this crate as a staticlib. Bindgen reads metadata from the
//! cdylib. The C ABI is the Core Audio path; UniFFI is the app API.

uniffi::setup_scaffolding!();

mod c_abi;
mod glow;
mod now_playing;

pub use c_abi::{
    lyrelight_c_abi_version, lyrelight_dsp_alloc_violations, lyrelight_dsp_drain_rb,
    lyrelight_dsp_free, lyrelight_dsp_new, lyrelight_dsp_reset, lyrelight_dsp_set_attack_release,
    lyrelight_rb_available, lyrelight_rb_free, lyrelight_rb_new, lyrelight_rb_pop_f32,
    lyrelight_rb_push_f32, LyrelightDspEngine, LyrelightDspFrame, LyrelightPcmRing,
    LYRELIGHT_C_ABI_VERSION,
};
pub use glow::{
    clamp_glow_settings, default_glow_settings, display_matches_target, extract_glow_palette,
    glow_module_allowed, glow_session_should_run, glow_shader_id, lerp_glow_palette,
    mocked_notch_height, mocked_notch_width, palette_crossfade_ms, system_audio_checklist_row,
    visual_drive_beat, visual_drive_loudness, ColorMode, DisplayTarget, DriveMode, GlowPalette,
    GlowSettings, GlowStyle, SystemAudioPermission,
};
pub use now_playing::{
    evaluate_now_playing, interpolated_position_ms, playback_poll_interval_ms, AutomationPermission,
    Checklist, ChecklistRow, ChecklistTone, NowPlayingEvaluation, PlaybackEvent, PlayerId,
    PlayerObservation, TrackSnapshot,
};

/// Product name from the portable core, exported to Swift.
#[uniffi::export]
pub fn product_name() -> String {
    lyrelight_core::product_name().to_string()
}

/// Bundle ID prefix from the portable core, exported to Swift.
#[uniffi::export]
pub fn bundle_id_prefix() -> String {
    lyrelight_core::bundle_id_prefix().to_string()
}
