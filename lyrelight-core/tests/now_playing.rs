use lyrelight_core::now_playing::{
    checklist, detect_playback_event, interpolated_position_ms, lyrics_module_allowed,
    playback_poll_interval_ms, select_now_playing, AutomationPermission, ChecklistTone,
    PlaybackEvent, PlayerId, PlayerObservation, TrackSnapshot, GLOW_STAYS_AVAILABLE_WHEN_AUTOMATION_DENIED,
    SEEK_DETECT_SLACK_MS,
};

fn track(
    player: PlayerId,
    id: &str,
    title: &str,
    playing: bool,
    position_ms: f64,
) -> TrackSnapshot {
    TrackSnapshot {
        player,
        track_id: id.to_string(),
        title: title.to_string(),
        artist: "Artist".to_string(),
        album: Some("Album".to_string()),
        duration_ms: Some(180_000),
        position_ms,
        playing,
    }
}

fn running(
    player: PlayerId,
    automation: AutomationPermission,
    snapshot: Option<TrackSnapshot>,
) -> PlayerObservation {
    PlayerObservation {
        player,
        running: true,
        automation,
        snapshot,
    }
}

fn stopped(player: PlayerId) -> PlayerObservation {
    PlayerObservation {
        player,
        running: false,
        automation: AutomationPermission::Unknown,
        snapshot: None,
    }
}

#[test]
fn poll_interval_is_500_ms() {
    assert_eq!(playback_poll_interval_ms(), 500);
}

#[test]
fn spotify_playing_track_is_selected() {
    let observations = [
        running(
            PlayerId::Spotify,
            AutomationPermission::Allowed,
            Some(track(PlayerId::Spotify, "sp-1", "Yellow", true, 12_000.0)),
        ),
        stopped(PlayerId::Music),
    ];
    let selected = select_now_playing(&observations, None).expect("spotify track");
    assert_eq!(selected.player, PlayerId::Spotify);
    assert_eq!(selected.title, "Yellow");
    assert_eq!(selected.artist, "Artist");
    assert_eq!(selected.album.as_deref(), Some("Album"));
    assert_eq!(selected.duration_ms, Some(180_000));
    assert_eq!(selected.position_ms, 12_000.0);
    assert!(selected.playing);
}

#[test]
fn music_playing_track_is_selected() {
    let observations = [
        stopped(PlayerId::Spotify),
        running(
            PlayerId::Music,
            AutomationPermission::Allowed,
            Some(track(PlayerId::Music, "mu-1", "Clair de Lune", true, 4_000.0)),
        ),
    ];
    let selected = select_now_playing(&observations, None).expect("music track");
    assert_eq!(selected.player, PlayerId::Music);
    assert_eq!(selected.title, "Clair de Lune");
}

#[test]
fn playing_player_wins_over_paused_player() {
    let observations = [
        running(
            PlayerId::Spotify,
            AutomationPermission::Allowed,
            Some(track(PlayerId::Spotify, "sp-1", "Paused Song", false, 1_000.0)),
        ),
        running(
            PlayerId::Music,
            AutomationPermission::Allowed,
            Some(track(PlayerId::Music, "mu-1", "Playing Song", true, 2_000.0)),
        ),
    ];
    let selected = select_now_playing(&observations, None).expect("playing music");
    assert_eq!(selected.player, PlayerId::Music);
    assert_eq!(selected.title, "Playing Song");
}

#[test]
fn previously_selected_player_is_kept_while_it_is_still_playing() {
    let previous = track(PlayerId::Music, "mu-1", "Playing Song", true, 2_000.0);
    let observations = [
        running(
            PlayerId::Spotify,
            AutomationPermission::Allowed,
            Some(track(PlayerId::Spotify, "sp-1", "Other Song", true, 3_000.0)),
        ),
        running(
            PlayerId::Music,
            AutomationPermission::Allowed,
            Some(track(PlayerId::Music, "mu-1", "Playing Song", true, 2_500.0)),
        ),
    ];
    let selected = select_now_playing(&observations, Some(&previous)).expect("kept music");
    assert_eq!(selected.player, PlayerId::Music);
}

#[test]
fn denied_automation_hides_that_player_track() {
    let observations = [
        running(
            PlayerId::Spotify,
            AutomationPermission::Denied,
            Some(track(PlayerId::Spotify, "sp-1", "Yellow", true, 12_000.0)),
        ),
        stopped(PlayerId::Music),
    ];
    assert!(select_now_playing(&observations, None).is_none());
}

#[test]
fn track_change_is_detected() {
    let prev = track(PlayerId::Spotify, "sp-1", "Yellow", true, 12_000.0);
    let next = track(PlayerId::Spotify, "sp-2", "Fix You", true, 0.0);
    assert_eq!(
        detect_playback_event(Some(&prev), Some(&next), 500),
        PlaybackEvent::TrackChanged
    );
}

#[test]
fn pause_is_detected() {
    let prev = track(PlayerId::Spotify, "sp-1", "Yellow", true, 12_000.0);
    let next = track(PlayerId::Spotify, "sp-1", "Yellow", false, 12_200.0);
    assert_eq!(
        detect_playback_event(Some(&prev), Some(&next), 500),
        PlaybackEvent::Pause
    );
}

#[test]
fn resume_is_detected() {
    let prev = track(PlayerId::Music, "mu-1", "Clair de Lune", false, 8_000.0);
    let next = track(PlayerId::Music, "mu-1", "Clair de Lune", true, 8_000.0);
    assert_eq!(
        detect_playback_event(Some(&prev), Some(&next), 500),
        PlaybackEvent::Resume
    );
}

#[test]
fn seek_is_detected_when_position_jumps_beyond_poll_progress() {
    let prev = track(PlayerId::Spotify, "sp-1", "Yellow", true, 10_000.0);
    let next = track(PlayerId::Spotify, "sp-1", "Yellow", true, 120_000.0);
    assert_eq!(
        detect_playback_event(Some(&prev), Some(&next), 500),
        PlaybackEvent::Seek
    );
}

#[test]
fn ordinary_progress_is_not_a_seek() {
    let prev = track(PlayerId::Spotify, "sp-1", "Yellow", true, 10_000.0);
    let next = track(
        PlayerId::Spotify,
        "sp-1",
        "Yellow",
        true,
        10_000.0 + 500.0 + (SEEK_DETECT_SLACK_MS as f64) / 2.0,
    );
    assert_eq!(
        detect_playback_event(Some(&prev), Some(&next), 500),
        PlaybackEvent::Unchanged
    );
}

#[test]
fn playing_position_interpolates_with_elapsed_time() {
    let snapshot = track(PlayerId::Spotify, "sp-1", "Yellow", true, 10_000.0);
    assert_eq!(interpolated_position_ms(&snapshot, 250), 10_250.0);
}

#[test]
fn paused_position_does_not_interpolate() {
    let snapshot = track(PlayerId::Spotify, "sp-1", "Yellow", false, 10_000.0);
    assert_eq!(interpolated_position_ms(&snapshot, 250), 10_000.0);
}

#[test]
fn checklist_names_missing_players() {
    let observations = [stopped(PlayerId::Spotify), stopped(PlayerId::Music)];
    let rows = checklist(&observations, None);
    assert_eq!(rows.player.tone, ChecklistTone::Red);
    assert!(rows.player.detail.contains("Spotify"));
    assert!(rows.player.detail.contains("Music.app"));
    assert!(rows.automation.fix_in_system_settings);
}

#[test]
fn checklist_names_a_missing_player_when_only_one_is_running() {
    let observations = [
        running(
            PlayerId::Spotify,
            AutomationPermission::Allowed,
            Some(track(PlayerId::Spotify, "sp-1", "Yellow", true, 1_000.0)),
        ),
        stopped(PlayerId::Music),
    ];
    let selected = select_now_playing(&observations, None);
    let rows = checklist(&observations, selected.as_ref());
    assert_eq!(rows.player.tone, ChecklistTone::Green);
    assert!(rows.player.detail.contains("Spotify"));
    assert!(rows.current_track.detail.contains("Yellow"));
}

#[test]
fn revoking_automation_turns_the_row_red() {
    let observations = [
        running(PlayerId::Spotify, AutomationPermission::Denied, None),
        stopped(PlayerId::Music),
    ];
    let rows = checklist(&observations, None);
    assert_eq!(rows.automation.tone, ChecklistTone::Red);
    assert!(rows.automation.detail.to_lowercase().contains("denied")
        || rows.automation.detail.to_lowercase().contains("revok"));
    assert!(rows.automation.fix_in_system_settings);
}

#[test]
fn denied_automation_keeps_lyrics_off_and_glow_available() {
    let observations = [
        running(PlayerId::Spotify, AutomationPermission::Denied, None),
        stopped(PlayerId::Music),
    ];
    assert!(!lyrics_module_allowed(&observations, None));
    assert!(GLOW_STAYS_AVAILABLE_WHEN_AUTOMATION_DENIED);
}

#[test]
fn denied_automation_on_one_player_keeps_lyrics_off_even_if_the_other_plays() {
    let observations = [
        running(PlayerId::Spotify, AutomationPermission::Denied, None),
        running(
            PlayerId::Music,
            AutomationPermission::Allowed,
            Some(track(PlayerId::Music, "mu-1", "Clair de Lune", true, 1_000.0)),
        ),
    ];
    let selected = select_now_playing(&observations, None);
    assert_eq!(selected.as_ref().map(|track| track.player), Some(PlayerId::Music));
    assert!(!lyrics_module_allowed(&observations, selected.as_ref()));
}

#[test]
fn allowed_automation_with_a_track_enables_lyrics() {
    let observations = [
        running(
            PlayerId::Spotify,
            AutomationPermission::Allowed,
            Some(track(PlayerId::Spotify, "sp-1", "Yellow", true, 1_000.0)),
        ),
        stopped(PlayerId::Music),
    ];
    let selected = select_now_playing(&observations, None);
    assert!(lyrics_module_allowed(&observations, selected.as_ref()));
}

#[test]
fn unknown_automation_timeout_does_not_by_itself_deny_lyrics() {
    let observations = [
        running(
            PlayerId::Spotify,
            AutomationPermission::Unknown,
            Some(track(PlayerId::Spotify, "sp-1", "Yellow", true, 1_000.0)),
        ),
        stopped(PlayerId::Music),
    ];
    let selected = select_now_playing(&observations, None);
    assert!(selected.is_some());
    assert!(lyrics_module_allowed(&observations, selected.as_ref()));
}
