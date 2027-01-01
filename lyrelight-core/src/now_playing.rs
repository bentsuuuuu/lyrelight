//! Now-playing selection, playback events, and the VS-01 checklist.
//!
//! The macOS shell polls Spotify and Music.app. This module decides which
//! player is current, detects seek / pause / resume, and builds checklist
//! rows. Player lock (FR-PB-04) and MediaRemote (FR-PB-03) stay out.

/// S3 met FR-PB-06 with a 500 ms poll; v1 keeps that interval.
pub const PLAYBACK_POLL_INTERVAL_MS: u64 = 500;

/// Position jump beyond one poll of progress plus this slack counts as a seek.
pub const SEEK_DETECT_SLACK_MS: u64 = 1_500;

/// Denied Automation must not block Glow (VS-05).
pub const GLOW_STAYS_AVAILABLE_WHEN_AUTOMATION_DENIED: bool = true;

/// Supported desktop players for this slice.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum PlayerId {
    Spotify,
    Music,
}

impl PlayerId {
    pub fn display_name(self) -> &'static str {
        match self {
            PlayerId::Spotify => "Spotify",
            PlayerId::Music => "Music.app",
        }
    }
}

/// Automation TCC as observed by the shell. `Unknown` covers a timed-out
/// `AEDeterminePermissionToAutomateTarget` check; the first Apple Event still
/// raises consent, so a loaded track may be used.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum AutomationPermission {
    Unknown,
    NotDetermined,
    Allowed,
    Denied,
}

/// One poll of a player.
#[derive(Clone, Debug, PartialEq)]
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

/// Shell observation of one supported player.
#[derive(Clone, Debug, PartialEq)]
pub struct PlayerObservation {
    pub player: PlayerId,
    pub running: bool,
    pub automation: AutomationPermission,
    pub snapshot: Option<TrackSnapshot>,
}

/// Playback transition between two selected snapshots.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum PlaybackEvent {
    Unchanged,
    TrackChanged,
    Seek,
    Pause,
    Resume,
    Stopped,
}

/// Checklist row colour. Red is the revoked / missing state.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ChecklistTone {
    Green,
    Amber,
    Red,
}

/// One FR-AP-03 partial row.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ChecklistRow {
    pub title: String,
    pub detail: String,
    pub tone: ChecklistTone,
    pub fix_in_system_settings: bool,
}

/// Player, Automation, and current-track rows for the popover.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Checklist {
    pub player: ChecklistRow,
    pub automation: ChecklistRow,
    pub current_track: ChecklistRow,
}

/// Poll interval kept from S3.
pub fn playback_poll_interval_ms() -> u64 {
    PLAYBACK_POLL_INTERVAL_MS
}

fn usable(observation: &PlayerObservation) -> bool {
    observation.running
        && observation.automation != AutomationPermission::Denied
        && observation.snapshot.is_some()
}

fn snapshot_for<'a>(
    observations: &'a [PlayerObservation],
    player: PlayerId,
) -> Option<&'a TrackSnapshot> {
    observations
        .iter()
        .find(|observation| observation.player == player && usable(observation))
        .and_then(|observation| observation.snapshot.as_ref())
}

/// Choose the current track. A playing player wins over a paused one. The
/// previously selected player is kept while it is still playing. Player lock
/// and last-played switching stay out of this slice (FR-PB-04).
pub fn select_now_playing(
    observations: &[PlayerObservation],
    previous: Option<&TrackSnapshot>,
) -> Option<TrackSnapshot> {
    if let Some(previous) = previous {
        if let Some(snapshot) = snapshot_for(observations, previous.player) {
            if snapshot.playing {
                return Some(snapshot.clone());
            }
        }
    }

    let playing = observations.iter().find_map(|observation| {
        observation
            .snapshot
            .as_ref()
            .filter(|snapshot| usable(observation) && snapshot.playing)
    });
    if let Some(snapshot) = playing {
        return Some(snapshot.clone());
    }

    if let Some(previous) = previous {
        if let Some(snapshot) = snapshot_for(observations, previous.player) {
            return Some(snapshot.clone());
        }
    }

    observations.iter().find_map(|observation| {
        observation
            .snapshot
            .as_ref()
            .filter(|_| usable(observation))
            .cloned()
    })
}

/// Detect track change, seek, pause, and resume from two selected snapshots.
pub fn detect_playback_event(
    previous: Option<&TrackSnapshot>,
    next: Option<&TrackSnapshot>,
    elapsed_ms: u64,
) -> PlaybackEvent {
    match (previous, next) {
        (None, None) => PlaybackEvent::Unchanged,
        (None, Some(_)) => PlaybackEvent::TrackChanged,
        (Some(_), None) => PlaybackEvent::Stopped,
        (Some(previous), Some(next)) => {
            if previous.player != next.player || previous.track_id != next.track_id {
                return PlaybackEvent::TrackChanged;
            }
            if previous.playing && !next.playing {
                return PlaybackEvent::Pause;
            }
            if !previous.playing && next.playing {
                return PlaybackEvent::Resume;
            }
            let expected = if previous.playing {
                previous.position_ms + elapsed_ms as f64
            } else {
                previous.position_ms
            };
            if (next.position_ms - expected).abs() > SEEK_DETECT_SLACK_MS as f64 {
                PlaybackEvent::Seek
            } else {
                PlaybackEvent::Unchanged
            }
        }
    }
}

/// Position shown between polls. Playing tracks advance with elapsed time.
pub fn interpolated_position_ms(snapshot: &TrackSnapshot, elapsed_ms: u64) -> f64 {
    let position = if snapshot.playing {
        snapshot.position_ms + elapsed_ms as f64
    } else {
        snapshot.position_ms
    };
    match snapshot.duration_ms {
        Some(duration) => position.min(duration as f64).max(0.0),
        None => position.max(0.0),
    }
}

fn names(players: &[PlayerId]) -> String {
    match players {
        [] => String::new(),
        [one] => one.display_name().to_string(),
        [first, second] => format!("{} and {}", first.display_name(), second.display_name()),
        rest => rest
            .iter()
            .map(|player| player.display_name())
            .collect::<Vec<_>>()
            .join(", "),
    }
}

fn observation_for(
    observations: &[PlayerObservation],
    player: PlayerId,
) -> Option<&PlayerObservation> {
    observations
        .iter()
        .find(|observation| observation.player == player)
}

/// Lyrics stay off when Automation is denied for any running player, or when
/// no usable track is selected. Glow is independent of Automation.
pub fn lyrics_module_allowed(
    observations: &[PlayerObservation],
    selected: Option<&TrackSnapshot>,
) -> bool {
    if observations.iter().any(|observation| {
        observation.running && observation.automation == AutomationPermission::Denied
    }) {
        return false;
    }
    selected.is_some()
}

/// Build the VS-01 checklist: player, Automation permission, current track.
pub fn checklist(observations: &[PlayerObservation], selected: Option<&TrackSnapshot>) -> Checklist {
    let running: Vec<PlayerId> = observations
        .iter()
        .filter(|observation| observation.running)
        .map(|observation| observation.player)
        .collect();
    let missing: Vec<PlayerId> = [PlayerId::Spotify, PlayerId::Music]
        .into_iter()
        .filter(|player| {
            observation_for(observations, *player)
                .map(|observation| !observation.running)
                .unwrap_or(true)
        })
        .collect();

    let player = if running.is_empty() {
        ChecklistRow {
            title: "Player".to_string(),
            detail: format!("{} are not running", names(&missing)),
            tone: ChecklistTone::Red,
            fix_in_system_settings: false,
        }
    } else if missing.is_empty() {
        ChecklistRow {
            title: "Player".to_string(),
            detail: format!("{} are running", names(&running)),
            tone: ChecklistTone::Green,
            fix_in_system_settings: false,
        }
    } else {
        ChecklistRow {
            title: "Player".to_string(),
            detail: format!(
                "{} is running. {} is not running.",
                names(&running),
                names(&missing)
            ),
            tone: ChecklistTone::Green,
            fix_in_system_settings: false,
        }
    };

    let denied: Vec<PlayerId> = observations
        .iter()
        .filter(|observation| {
            observation.running && observation.automation == AutomationPermission::Denied
        })
        .map(|observation| observation.player)
        .collect();
    let pending: Vec<PlayerId> = observations
        .iter()
        .filter(|observation| {
            observation.running
                && matches!(
                    observation.automation,
                    AutomationPermission::NotDetermined | AutomationPermission::Unknown
                )
        })
        .map(|observation| observation.player)
        .collect();

    let automation = if !denied.is_empty() {
        ChecklistRow {
            title: "Automation permission".to_string(),
            detail: format!(
                "Automation denied for {}. Lyrics stay off until it is granted.",
                names(&denied)
            ),
            tone: ChecklistTone::Red,
            fix_in_system_settings: true,
        }
    } else if running.is_empty() {
        ChecklistRow {
            title: "Automation permission".to_string(),
            detail: "Automation is checked when Spotify or Music.app is running.".to_string(),
            tone: ChecklistTone::Amber,
            fix_in_system_settings: true,
        }
    } else if !pending.is_empty() {
        ChecklistRow {
            title: "Automation permission".to_string(),
            detail: format!("Waiting for Automation permission for {}.", names(&pending)),
            tone: ChecklistTone::Amber,
            fix_in_system_settings: true,
        }
    } else {
        ChecklistRow {
            title: "Automation permission".to_string(),
            detail: "Automation is granted for the running player.".to_string(),
            tone: ChecklistTone::Green,
            fix_in_system_settings: true,
        }
    };

    let current_track = if let Some(selected) = selected {
        ChecklistRow {
            title: "Current track".to_string(),
            detail: format!("{} — {} ({})", selected.title, selected.artist, selected.player.display_name()),
            tone: ChecklistTone::Green,
            fix_in_system_settings: false,
        }
    } else if !denied.is_empty() {
        ChecklistRow {
            title: "Current track".to_string(),
            detail: "No track: Automation permission is denied.".to_string(),
            tone: ChecklistTone::Red,
            fix_in_system_settings: true,
        }
    } else if running.is_empty() {
        ChecklistRow {
            title: "Current track".to_string(),
            detail: "No track: Spotify and Music.app are not running.".to_string(),
            tone: ChecklistTone::Red,
            fix_in_system_settings: false,
        }
    } else {
        ChecklistRow {
            title: "Current track".to_string(),
            detail: format!("No track loaded in {}.", names(&running)),
            tone: ChecklistTone::Amber,
            fix_in_system_settings: false,
        }
    };

    Checklist {
        player,
        automation,
        current_track,
    }
}
