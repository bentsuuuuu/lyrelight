//! UniFFI wrappers around portable now-playing logic.

use lyrelight_core::now_playing as core;

/// Supported desktop players for VS-01.
#[derive(Clone, Copy, Debug, PartialEq, Eq, uniffi::Enum)]
pub enum PlayerId {
    Spotify,
    Music,
}

impl From<PlayerId> for core::PlayerId {
    fn from(value: PlayerId) -> Self {
        match value {
            PlayerId::Spotify => core::PlayerId::Spotify,
            PlayerId::Music => core::PlayerId::Music,
        }
    }
}

impl From<core::PlayerId> for PlayerId {
    fn from(value: core::PlayerId) -> Self {
        match value {
            core::PlayerId::Spotify => PlayerId::Spotify,
            core::PlayerId::Music => PlayerId::Music,
        }
    }
}

/// Automation TCC state reported by the shell.
#[derive(Clone, Copy, Debug, PartialEq, Eq, uniffi::Enum)]
pub enum AutomationPermission {
    Unknown,
    NotDetermined,
    Allowed,
    Denied,
}

impl From<AutomationPermission> for core::AutomationPermission {
    fn from(value: AutomationPermission) -> Self {
        match value {
            AutomationPermission::Unknown => core::AutomationPermission::Unknown,
            AutomationPermission::NotDetermined => core::AutomationPermission::NotDetermined,
            AutomationPermission::Allowed => core::AutomationPermission::Allowed,
            AutomationPermission::Denied => core::AutomationPermission::Denied,
        }
    }
}

/// One poll of a player.
#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct TrackSnapshot {
    pub player: PlayerId,
    pub track_id: String,
    pub title: String,
    pub artist: String,
    pub album: Option<String>,
    pub duration_ms: Option<u64>,
    pub position_ms: f64,
    pub playing: bool,
}

impl From<TrackSnapshot> for core::TrackSnapshot {
    fn from(value: TrackSnapshot) -> Self {
        core::TrackSnapshot {
            player: value.player.into(),
            track_id: value.track_id,
            title: value.title,
            artist: value.artist,
            album: value.album,
            duration_ms: value.duration_ms,
            position_ms: value.position_ms,
            playing: value.playing,
        }
    }
}

impl From<core::TrackSnapshot> for TrackSnapshot {
    fn from(value: core::TrackSnapshot) -> Self {
        TrackSnapshot {
            player: value.player.into(),
            track_id: value.track_id,
            title: value.title,
            artist: value.artist,
            album: value.album,
            duration_ms: value.duration_ms,
            position_ms: value.position_ms,
            playing: value.playing,
        }
    }
}

/// Shell observation of one supported player.
#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct PlayerObservation {
    pub player: PlayerId,
    pub running: bool,
    pub automation: AutomationPermission,
    pub snapshot: Option<TrackSnapshot>,
}

impl From<PlayerObservation> for core::PlayerObservation {
    fn from(value: PlayerObservation) -> Self {
        core::PlayerObservation {
            player: value.player.into(),
            running: value.running,
            automation: value.automation.into(),
            snapshot: value.snapshot.map(Into::into),
        }
    }
}

/// Playback transition between two selected snapshots.
#[derive(Clone, Copy, Debug, PartialEq, Eq, uniffi::Enum)]
pub enum PlaybackEvent {
    Unchanged,
    TrackChanged,
    Seek,
    Pause,
    Resume,
    Stopped,
}

impl From<core::PlaybackEvent> for PlaybackEvent {
    fn from(value: core::PlaybackEvent) -> Self {
        match value {
            core::PlaybackEvent::Unchanged => PlaybackEvent::Unchanged,
            core::PlaybackEvent::TrackChanged => PlaybackEvent::TrackChanged,
            core::PlaybackEvent::Seek => PlaybackEvent::Seek,
            core::PlaybackEvent::Pause => PlaybackEvent::Pause,
            core::PlaybackEvent::Resume => PlaybackEvent::Resume,
            core::PlaybackEvent::Stopped => PlaybackEvent::Stopped,
        }
    }
}

/// Checklist row colour.
#[derive(Clone, Copy, Debug, PartialEq, Eq, uniffi::Enum)]
pub enum ChecklistTone {
    Green,
    Amber,
    Red,
}

impl From<core::ChecklistTone> for ChecklistTone {
    fn from(value: core::ChecklistTone) -> Self {
        match value {
            core::ChecklistTone::Green => ChecklistTone::Green,
            core::ChecklistTone::Amber => ChecklistTone::Amber,
            core::ChecklistTone::Red => ChecklistTone::Red,
        }
    }
}

/// One checklist row.
#[derive(Clone, Debug, PartialEq, Eq, uniffi::Record)]
pub struct ChecklistRow {
    pub title: String,
    pub detail: String,
    pub tone: ChecklistTone,
    pub fix_in_system_settings: bool,
}

impl From<core::ChecklistRow> for ChecklistRow {
    fn from(value: core::ChecklistRow) -> Self {
        ChecklistRow {
            title: value.title,
            detail: value.detail,
            tone: value.tone.into(),
            fix_in_system_settings: value.fix_in_system_settings,
        }
    }
}

/// Player, Automation, and current-track rows.
#[derive(Clone, Debug, PartialEq, Eq, uniffi::Record)]
pub struct Checklist {
    pub player: ChecklistRow,
    pub automation: ChecklistRow,
    pub current_track: ChecklistRow,
}

impl From<core::Checklist> for Checklist {
    fn from(value: core::Checklist) -> Self {
        Checklist {
            player: value.player.into(),
            automation: value.automation.into(),
            current_track: value.current_track.into(),
        }
    }
}

/// Result of one now-playing evaluation.
#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct NowPlayingEvaluation {
    pub selected: Option<TrackSnapshot>,
    pub event: PlaybackEvent,
    pub checklist: Checklist,
    pub lyrics_module_allowed: bool,
    pub glow_module_allowed: bool,
}

fn to_core_observations(observations: Vec<PlayerObservation>) -> Vec<core::PlayerObservation> {
    observations.into_iter().map(Into::into).collect()
}

/// Poll interval kept from S3 (500 ms).
#[uniffi::export]
pub fn playback_poll_interval_ms() -> u64 {
    core::playback_poll_interval_ms()
}

/// Evaluate player observations from the shell.
#[uniffi::export]
pub fn evaluate_now_playing(
    observations: Vec<PlayerObservation>,
    previous: Option<TrackSnapshot>,
    elapsed_ms: u64,
) -> NowPlayingEvaluation {
    let observations = to_core_observations(observations);
    let previous_core = previous.map(core::TrackSnapshot::from);
    let selected = core::select_now_playing(&observations, previous_core.as_ref());
    let event = core::detect_playback_event(
        previous_core.as_ref(),
        selected.as_ref(),
        elapsed_ms,
    );
    let checklist = core::checklist(&observations, selected.as_ref());
    let lyrics_module_allowed = core::lyrics_module_allowed(&observations, selected.as_ref());
    NowPlayingEvaluation {
        selected: selected.map(Into::into),
        event: event.into(),
        checklist: checklist.into(),
        lyrics_module_allowed,
        glow_module_allowed: true,
    }
}

/// Interpolate position between 500 ms polls.
#[uniffi::export]
pub fn interpolated_position_ms(snapshot: TrackSnapshot, elapsed_ms: u64) -> f64 {
    core::interpolated_position_ms(&snapshot.into(), elapsed_ms)
}
