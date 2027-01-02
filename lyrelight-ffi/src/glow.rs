//! UniFFI wrappers around portable glow policy. PCM stays on the C ABI.

use lyrelight_core::glow as core;
use lyrelight_core::palette as palette_core;

use crate::now_playing::{ChecklistRow, ChecklistTone as FfiChecklistTone};

#[derive(Clone, Copy, Debug, PartialEq, Eq, uniffi::Enum)]
pub enum GlowStyle {
    G1Pulse,
    G3FlowTrace,
    G7Breathing,
    G8Aurora,
}

impl From<GlowStyle> for core::GlowStyle {
    fn from(value: GlowStyle) -> Self {
        match value {
            GlowStyle::G1Pulse => core::GlowStyle::G1Pulse,
            GlowStyle::G3FlowTrace => core::GlowStyle::G3FlowTrace,
            GlowStyle::G7Breathing => core::GlowStyle::G7Breathing,
            GlowStyle::G8Aurora => core::GlowStyle::G8Aurora,
        }
    }
}

impl From<core::GlowStyle> for GlowStyle {
    fn from(value: core::GlowStyle) -> Self {
        match value {
            core::GlowStyle::G1Pulse => GlowStyle::G1Pulse,
            core::GlowStyle::G3FlowTrace => GlowStyle::G3FlowTrace,
            core::GlowStyle::G7Breathing => GlowStyle::G7Breathing,
            core::GlowStyle::G8Aurora => GlowStyle::G8Aurora,
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, uniffi::Enum)]
pub enum ColorMode {
    Single,
    TwoColorGradient,
}

impl From<ColorMode> for core::ColorMode {
    fn from(value: ColorMode) -> Self {
        match value {
            ColorMode::Single => core::ColorMode::Single,
            ColorMode::TwoColorGradient => core::ColorMode::TwoColorGradient,
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, uniffi::Enum)]
pub enum DriveMode {
    Beat,
    Steady,
}

impl From<DriveMode> for core::DriveMode {
    fn from(value: DriveMode) -> Self {
        match value {
            DriveMode::Beat => core::DriveMode::Beat,
            DriveMode::Steady => core::DriveMode::Steady,
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, uniffi::Enum)]
pub enum DisplayTarget {
    BuiltIn,
    External,
    All,
}

impl From<DisplayTarget> for core::DisplayTarget {
    fn from(value: DisplayTarget) -> Self {
        match value {
            DisplayTarget::BuiltIn => core::DisplayTarget::BuiltIn,
            DisplayTarget::External => core::DisplayTarget::External,
            DisplayTarget::All => core::DisplayTarget::All,
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, uniffi::Enum)]
pub enum SystemAudioPermission {
    Unknown,
    NotDetermined,
    Allowed,
    Denied,
}

impl From<SystemAudioPermission> for core::SystemAudioPermission {
    fn from(value: SystemAudioPermission) -> Self {
        match value {
            SystemAudioPermission::Unknown => core::SystemAudioPermission::Unknown,
            SystemAudioPermission::NotDetermined => core::SystemAudioPermission::NotDetermined,
            SystemAudioPermission::Allowed => core::SystemAudioPermission::Allowed,
            SystemAudioPermission::Denied => core::SystemAudioPermission::Denied,
        }
    }
}

#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct GlowSettings {
    pub enabled: bool,
    pub style: GlowStyle,
    pub color_mode: ColorMode,
    pub drive: DriveMode,
    pub thickness: f32,
    pub glow: f32,
    pub attack_ms: f32,
    pub release_ms: f32,
    pub display_target: DisplayTarget,
    pub reduce_motion: bool,
}

impl From<GlowSettings> for core::GlowSettings {
    fn from(value: GlowSettings) -> Self {
        core::GlowSettings {
            enabled: value.enabled,
            style: value.style.into(),
            color_mode: value.color_mode.into(),
            drive: value.drive.into(),
            thickness: value.thickness,
            glow: value.glow,
            attack_ms: value.attack_ms,
            release_ms: value.release_ms,
            display_target: value.display_target.into(),
            reduce_motion: value.reduce_motion,
        }
        .clamped()
    }
}

impl From<core::GlowSettings> for GlowSettings {
    fn from(value: core::GlowSettings) -> Self {
        GlowSettings {
            enabled: value.enabled,
            style: value.style.into(),
            color_mode: match value.color_mode {
                core::ColorMode::Single => ColorMode::Single,
                core::ColorMode::TwoColorGradient => ColorMode::TwoColorGradient,
            },
            drive: match value.drive {
                core::DriveMode::Beat => DriveMode::Beat,
                core::DriveMode::Steady => DriveMode::Steady,
            },
            thickness: value.thickness,
            glow: value.glow,
            attack_ms: value.attack_ms,
            release_ms: value.release_ms,
            display_target: match value.display_target {
                core::DisplayTarget::BuiltIn => DisplayTarget::BuiltIn,
                core::DisplayTarget::External => DisplayTarget::External,
                core::DisplayTarget::All => DisplayTarget::All,
            },
            reduce_motion: value.reduce_motion,
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, uniffi::Record)]
pub struct GlowPalette {
    pub color_a_r: f32,
    pub color_a_g: f32,
    pub color_a_b: f32,
    pub color_b_r: f32,
    pub color_b_g: f32,
    pub color_b_b: f32,
}

impl From<palette_core::GlowPalette> for GlowPalette {
    fn from(value: palette_core::GlowPalette) -> Self {
        GlowPalette {
            color_a_r: value.color_a[0],
            color_a_g: value.color_a[1],
            color_a_b: value.color_a[2],
            color_b_r: value.color_b[0],
            color_b_g: value.color_b[1],
            color_b_b: value.color_b[2],
        }
    }
}

fn checklist_tone(tone: core::ChecklistTone) -> FfiChecklistTone {
    match tone {
        core::ChecklistTone::Green => FfiChecklistTone::Green,
        core::ChecklistTone::Amber => FfiChecklistTone::Amber,
        core::ChecklistTone::Red => FfiChecklistTone::Red,
    }
}

#[uniffi::export]
pub fn default_glow_settings() -> GlowSettings {
    core::GlowSettings::default().into()
}

#[uniffi::export]
pub fn clamp_glow_settings(settings: GlowSettings) -> GlowSettings {
    core::GlowSettings::from(settings).into()
}

#[uniffi::export]
pub fn glow_shader_id(settings: GlowSettings) -> f32 {
    core::GlowSettings::from(settings).shader_id()
}

#[uniffi::export]
pub fn glow_module_allowed(permission: SystemAudioPermission, enabled: bool) -> bool {
    core::glow_module_allowed(permission.into(), enabled)
}

#[uniffi::export]
pub fn glow_session_should_run(
    enabled: bool,
    permission: SystemAudioPermission,
    track_playing: bool,
    automation_denied: bool,
) -> bool {
    core::glow_session_should_run(core::GlowActivityInput {
        enabled,
        permission: permission.into(),
        track_playing,
        automation_denied,
    })
}

#[uniffi::export]
pub fn display_matches_target(target: DisplayTarget, is_builtin: bool) -> bool {
    core::display_matches_target(target.into(), is_builtin)
}

#[uniffi::export]
pub fn mocked_notch_width(screen_width: f32, screen_height: f32) -> f32 {
    core::mocked_notch_for_screen(screen_width, screen_height).0
}

#[uniffi::export]
pub fn mocked_notch_height(screen_width: f32, screen_height: f32) -> f32 {
    core::mocked_notch_for_screen(screen_width, screen_height).1
}

#[uniffi::export]
pub fn system_audio_checklist_row(permission: SystemAudioPermission) -> ChecklistRow {
    let row = core::system_audio_checklist_row(permission.into());
    ChecklistRow {
        title: row.title,
        detail: row.detail,
        tone: checklist_tone(row.tone),
        fix_in_system_settings: row.fix_in_system_settings,
    }
}

#[uniffi::export]
pub fn extract_glow_palette(pixels: Vec<u8>) -> GlowPalette {
    palette_core::extract_palette_rgb8(&pixels).into()
}

#[uniffi::export]
pub fn palette_crossfade_ms() -> u64 {
    palette_core::PALETTE_CROSSFADE_MS
}

#[uniffi::export]
pub fn lerp_glow_palette(from: GlowPalette, to: GlowPalette, t: f32) -> GlowPalette {
    let from_core = palette_core::GlowPalette {
        color_a: [from.color_a_r, from.color_a_g, from.color_a_b],
        color_b: [from.color_b_r, from.color_b_g, from.color_b_b],
    };
    let to_core = palette_core::GlowPalette {
        color_a: [to.color_a_r, to.color_a_g, to.color_a_b],
        color_b: [to.color_b_r, to.color_b_g, to.color_b_b],
    };
    palette_core::lerp_palette(from_core, to_core, t).into()
}

#[uniffi::export]
pub fn visual_drive_beat(settings: GlowSettings, envelope: f32, loudness: f32, time_s: f32) -> f32 {
    core::visual_drive(&settings.into(), envelope, loudness, time_s).0
}

#[uniffi::export]
pub fn visual_drive_loudness(
    settings: GlowSettings,
    envelope: f32,
    loudness: f32,
    time_s: f32,
) -> f32 {
    core::visual_drive(&settings.into(), envelope, loudness, time_s).1
}
