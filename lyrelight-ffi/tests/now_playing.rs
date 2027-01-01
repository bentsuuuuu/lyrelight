use lyrelight_ffi::{
    evaluate_now_playing, playback_poll_interval_ms, AutomationPermission, ChecklistTone, PlayerId,
    PlayerObservation, TrackSnapshot,
};

#[test]
fn ffi_poll_interval_is_500_ms() {
    assert_eq!(playback_poll_interval_ms(), 500);
}

#[test]
fn ffi_selects_spotify_and_turns_denied_automation_red() {
    let playing = TrackSnapshot {
        player: PlayerId::Spotify,
        track_id: "sp-1".into(),
        title: "Yellow".into(),
        artist: "Coldplay".into(),
        album: Some("Parachutes".into()),
        duration_ms: Some(266_000),
        position_ms: 1_000.0,
        playing: true,
    };
    let allowed = evaluate_now_playing(
        vec![
            PlayerObservation {
                player: PlayerId::Spotify,
                running: true,
                automation: AutomationPermission::Allowed,
                snapshot: Some(playing),
            },
            PlayerObservation {
                player: PlayerId::Music,
                running: false,
                automation: AutomationPermission::Unknown,
                snapshot: None,
            },
        ],
        None,
        500,
    );
    assert_eq!(
        allowed.selected.as_ref().map(|track| track.title.as_str()),
        Some("Yellow")
    );
    assert!(allowed.lyrics_module_allowed);
    assert!(allowed.glow_module_allowed);

    let denied = evaluate_now_playing(
        vec![
            PlayerObservation {
                player: PlayerId::Spotify,
                running: true,
                automation: AutomationPermission::Denied,
                snapshot: None,
            },
            PlayerObservation {
                player: PlayerId::Music,
                running: false,
                automation: AutomationPermission::Unknown,
                snapshot: None,
            },
        ],
        None,
        500,
    );
    assert!(denied.selected.is_none());
    assert_eq!(denied.checklist.automation.tone, ChecklistTone::Red);
    assert!(!denied.lyrics_module_allowed);
    assert!(denied.glow_module_allowed);
}
