//! Glow styles, session policy, Reduce Motion, displays, and the checklist row.

pub use crate::now_playing::{ChecklistRow, ChecklistTone};
use crate::palette::GlowPalette;

/// v1 glow styles from #12. Default is G1 Pulse.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum GlowStyle {
    G1Pulse,
    G3FlowTrace,
    G7Breathing,
    G8Aurora,
}

impl GlowStyle {
    pub fn display_name(self) -> &'static str {
        match self {
            GlowStyle::G1Pulse => "G1 Pulse",
            GlowStyle::G3FlowTrace => "G3 Flow trace",
            GlowStyle::G7Breathing => "G7 Breathing",
            GlowStyle::G8Aurora => "G8 Aurora",
        }
    }

    /// Shader id written into Metal uniforms.
    pub fn shader_id(self) -> f32 {
        match self {
            GlowStyle::G1Pulse => 0.0,
            GlowStyle::G3FlowTrace => 1.0,
            GlowStyle::G7Breathing => 2.0,
            GlowStyle::G8Aurora => 3.0,
        }
    }
}

pub const DEFAULT_GLOW_STYLE: GlowStyle = GlowStyle::G1Pulse;
pub const STATIC_G1_SHADER_ID: f32 = 4.0;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ColorMode {
    Single,
    TwoColorGradient,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum DriveMode {
    Beat,
    Steady,
}

/// FR-GL-06 display target.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum DisplayTarget {
    BuiltIn,
    External,
    All,
}

/// System Audio Recording TCC. Denied keeps Glow off; Lyrics can still run.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum SystemAudioPermission {
    Unknown,
    NotDetermined,
    Allowed,
    Denied,
}

/// Live Glow controls. Changes apply without restart (FR-GL-04).
#[derive(Clone, Debug, PartialEq)]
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

impl Default for GlowSettings {
    fn default() -> Self {
        Self {
            enabled: true,
            style: DEFAULT_GLOW_STYLE,
            color_mode: ColorMode::TwoColorGradient,
            drive: DriveMode::Beat,
            thickness: 1.0,
            glow: 1.0,
            attack_ms: 5.0,
            release_ms: 160.0,
            display_target: DisplayTarget::All,
            reduce_motion: false,
        }
    }
}

impl GlowSettings {
    pub fn clamped(mut self) -> Self {
        self.thickness = self.thickness.clamp(0.25, 3.0);
        self.glow = self.glow.clamp(0.15, 2.5);
        self.attack_ms = self.attack_ms.clamp(1.0, 80.0);
        self.release_ms = self.release_ms.clamp(20.0, 800.0);
        self
    }

    /// Reduce Motion replaces every glow style with static G1 (NFR-AX-01).
    pub fn effective_style(&self) -> GlowStyle {
        if self.reduce_motion {
            GlowStyle::G1Pulse
        } else {
            self.style
        }
    }

    pub fn shader_id(&self) -> f32 {
        if self.reduce_motion {
            STATIC_G1_SHADER_ID
        } else {
            self.style.shader_id()
        }
    }
}

/// Whether a display should show Glow.
pub fn display_matches_target(target: DisplayTarget, is_builtin: bool) -> bool {
    match target {
        DisplayTarget::All => true,
        DisplayTarget::BuiltIn => is_builtin,
        DisplayTarget::External => !is_builtin,
    }
}

/// Mocked M2 notch safe area accepted for v1 (FR-GL-07). Real notch stays fog.
pub fn mocked_notch_for_screen(width: f32, height: f32) -> (f32, f32) {
    let notch_w = (width * 0.135).clamp(150.0, 204.0);
    let notch_h = if height >= 900.0 { 36.0 } else { 32.0 };
    (notch_w, notch_h)
}

/// Glow stays off when System Audio is denied. Automation denial does not
/// block Glow.
pub fn glow_module_allowed(permission: SystemAudioPermission, enabled: bool) -> bool {
    enabled && permission != SystemAudioPermission::Denied
}

/// Inputs for start/stop of the tap and render loop.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct GlowActivityInput {
    pub enabled: bool,
    pub permission: SystemAudioPermission,
    pub track_playing: bool,
    pub automation_denied: bool,
}

/// FR-GL-08: no playing track stops the tap and the render loop.
/// Denied Automation cannot observe playback, so Glow may follow system audio.
pub fn glow_session_should_run(input: GlowActivityInput) -> bool {
    if !glow_module_allowed(input.permission, input.enabled) {
        return false;
    }
    if input.track_playing {
        return true;
    }
    input.automation_denied
}

/// Render loop runs while the session is active. Silence still presents one
/// clear frame then drops the display link (PF-03).
pub fn glow_render_should_run(session_running: bool) -> bool {
    session_running
}

/// Checklist row for System Audio Recording (FR-AP-03 partial).
pub fn system_audio_checklist_row(permission: SystemAudioPermission) -> ChecklistRow {
    match permission {
        SystemAudioPermission::Denied => ChecklistRow {
            title: "System Audio permission".to_string(),
            detail: "System Audio Recording is denied. Glow stays off until it is granted. Lyrics can still run.".to_string(),
            tone: ChecklistTone::Red,
            fix_in_system_settings: true,
        },
        SystemAudioPermission::NotDetermined | SystemAudioPermission::Unknown => ChecklistRow {
            title: "System Audio permission".to_string(),
            detail: "System Audio Recording is needed before Glow can follow the music.".to_string(),
            tone: ChecklistTone::Amber,
            fix_in_system_settings: true,
        },
        SystemAudioPermission::Allowed => ChecklistRow {
            title: "System Audio permission".to_string(),
            detail: "System Audio Recording is granted.".to_string(),
            tone: ChecklistTone::Green,
            fix_in_system_settings: true,
        },
    }
}

/// Drive envelope for the renderer: beat pulse, loudness, or a steady hold.
pub fn visual_drive(
    settings: &GlowSettings,
    envelope: f32,
    loudness: f32,
    time_s: f32,
) -> (f32, f32) {
    if settings.reduce_motion {
        return (0.28, 0.45);
    }
    match settings.drive {
        DriveMode::Steady => (0.32, 0.40),
        DriveMode::Beat => {
            if settings.effective_style() == GlowStyle::G7Breathing {
                let breath = 0.45 + 0.28 * (time_s * 0.55).sin();
                (breath, loudness)
            } else {
                (envelope, loudness)
            }
        }
    }
}

/// Default palette used until artwork arrives.
pub fn default_palette() -> GlowPalette {
    GlowPalette::FALLBACK
}
