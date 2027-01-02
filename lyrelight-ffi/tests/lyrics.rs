use lyrelight_ffi::{
    default_lyric_style, lyrics_fetch_hosts, lyrics_provider_timeout_ms, LyricsEngine, LyricsQuery,
};
use std::path::PathBuf;

fn temp_dir() -> PathBuf {
    let dir = std::env::temp_dir().join(format!(
        "lyrelight-ffi-lyrics-{}-{}",
        std::process::id(),
        std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_nanos()
    ));
    std::fs::create_dir_all(&dir).unwrap();
    dir
}

#[test]
fn ffi_exposes_provider_list_and_l1_default() {
    assert_eq!(default_lyric_style(), "L1");
    assert_eq!(lyrics_provider_timeout_ms(), 3_000);
    assert_eq!(lyrics_fetch_hosts(), vec!["lrclib.net".to_string()]);

    let dir = temp_dir();
    let local = dir.join("local");
    std::fs::create_dir_all(&local).unwrap();
    std::fs::write(
        local.join("Coldplay - Yellow.lrc"),
        "[00:01.00]Local overlay line\n[00:04.00]Next\n",
    )
    .unwrap();
    let engine = LyricsEngine::new(
        dir.join("cache.sqlite").to_string_lossy().into_owned(),
        local.to_string_lossy().into_owned(),
    );
    let providers = engine.providers();
    assert!(providers
        .iter()
        .any(|provider| provider.id == "lrclib" && provider.enabled));
    assert!(providers.iter().any(|provider| provider.id == "local-lrc"));
    assert!(engine.set_provider_enabled("lrclib".into(), false));
    assert!(
        !engine
            .providers()
            .into_iter()
            .find(|provider| provider.id == "lrclib")
            .unwrap()
            .enabled
    );
    assert!(engine.set_provider_order(vec!["lrclib".into(), "local-lrc".into()]));

    let result = engine.fetch(LyricsQuery {
        title: "Yellow".into(),
        artist: "Coldplay".into(),
        album: Some("Parachutes".into()),
        duration_ms: Some(266_000),
    });
    assert!(result.loaded);
    assert_eq!(result.provider_id.as_deref(), Some("local-lrc"));
    let frame = engine.query_at(1_200.0);
    assert!(frame.has_lyrics);
    assert!(frame.line_text.contains("Local overlay line"));
    assert!(frame.estimated);
}
