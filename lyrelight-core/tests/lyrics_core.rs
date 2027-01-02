use lyrelight_core::lyrics::{
    current_word_index, estimate_line_timed_words, interpolate_position_ms, lyrics_checklist_row,
    parse_lyrics, parse_retry_after, query_document, segment_line, segment_words, HttpGet,
    HttpResponse, LocalFolderProvider, LrclibProvider, LyricsCache, LyricsChecklistTone,
    LyricsProvider, LyricsQuery, LyricsService, ProviderError, ProviderPayload, ProviderRegistry,
    SyncAnchor, DEFAULT_LYRIC_STYLE, LRCLIB_HOST,
};
use std::path::PathBuf;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::Arc;
use std::time::Duration;

fn query() -> LyricsQuery {
    LyricsQuery {
        title: "Yellow".into(),
        artist: "Coldplay".into(),
        album: Some("Parachutes".into()),
        duration_ms: Some(266_000),
    }
}

#[test]
fn default_lyric_style_is_l1_karaoke_fill() {
    assert_eq!(DEFAULT_LYRIC_STYLE, "L1");
}

#[test]
fn thai_line_highlights_three_words() {
    let words = segment_words("ฉันรักเธอ");
    assert_eq!(words.len(), 3, "got {words:?}");
}

#[test]
fn line_timed_lyrics_are_marked_estimated() {
    let mut document = parse_lyrics("[00:01.00]Look at the stars\n[00:04.00]Shine\n").unwrap();
    estimate_line_timed_words(&mut document);
    assert!(document.estimated);
    assert!(document.lines[0].words.len() >= 3);
}

#[test]
fn mixed_elrc_keeps_word_timed_lines_unestimated() {
    let mut document =
        parse_lyrics("[00:01.00]Plain line timed\n[00:04.00]<00:04.00>Word <00:04.50>timed\n")
            .unwrap();
    estimate_line_timed_words(&mut document);
    assert!(document.lines[0].estimated);
    assert!(!document.lines[1].estimated);
    let word_frame = query_document(&document, 4_200.0);
    assert_eq!(word_frame.line_text, "Word timed");
    assert!(!word_frame.estimated);
}

#[test]
fn line_timed_fill_is_not_a_naive_even_split() {
    let mut document = parse_lyrics("[00:00.00]I everything\n[00:10.00]Later\n").unwrap();
    estimate_line_timed_words(&mut document);
    let words = &document.lines[0].words;
    assert_eq!(words.len(), 2);
    let first = words[0].end_ms - words[0].start_ms;
    let second = words[1].end_ms - words[1].start_ms;
    assert_ne!(
        first, second,
        "phonetic weights should differ for I vs everything"
    );
    let active = words.last().unwrap().end_ms - words.first().unwrap().start_ms;
    assert!(
        active < 10_000,
        "gap cap should finish before the 10s line window, got {active}"
    );
}

#[test]
fn binary_search_finds_the_current_word() {
    let document =
        parse_lyrics("[00:10.00]<00:10.00>Look <00:10.40>at <00:10.70>the <00:11.00>stars\n")
            .unwrap();
    let words = &document.lines[0].words;
    assert_eq!(current_word_index(words, 10_000.0), Some(0));
    assert_eq!(current_word_index(words, 10_500.0), Some(1));
    assert_eq!(current_word_index(words, 11_200.0), Some(3));
}

#[test]
fn interpolation_advances_only_while_playing() {
    let playing = SyncAnchor {
        position_ms: 10_000.0,
        playing: true,
    };
    let paused = SyncAnchor {
        position_ms: 10_000.0,
        playing: false,
    };
    assert_eq!(interpolate_position_ms(playing, 250), 10_250.0);
    assert_eq!(interpolate_position_ms(paused, 250), 10_000.0);
}

#[test]
fn query_after_seek_to_two_minutes_matches_that_line() {
    let mut document =
        parse_lyrics("[00:10.00]Intro\n[02:00.00]At two minutes\n[02:08.00]After\n").unwrap();
    estimate_line_timed_words(&mut document);
    let frame = query_document(&document, 120_000.0);
    assert_eq!(frame.line_text, "At two minutes");
}

struct ScriptedHttp {
    status: u16,
    body: String,
    retry_after: Option<u64>,
    hits: AtomicUsize,
}

impl HttpGet for ScriptedHttp {
    fn get(
        &self,
        url: &str,
        user_agent: &str,
        _timeout: Duration,
    ) -> Result<HttpResponse, ProviderError> {
        self.hits.fetch_add(1, Ordering::SeqCst);
        assert!(url.starts_with("https://lrclib.net/api/"));
        assert!(user_agent.starts_with("Lyrelight/"));
        assert!(user_agent.contains("github.com/bentsuuuuu/lyrelight"));
        if url.contains("/api/search?") {
            return Ok(HttpResponse {
                status: 200,
                retry_after_secs: None,
                body: "[]".into(),
            });
        }
        assert!(url.starts_with("https://lrclib.net/api/get?"));
        assert!(url.contains("track_name=Yellow"));
        assert!(url.contains("artist_name=Coldplay"));
        assert!(url.contains("duration=266"));
        Ok(HttpResponse {
            status: self.status,
            retry_after_secs: self.retry_after,
            body: self.body.clone(),
        })
    }
}

#[test]
fn lrclib_get_uses_track_fields_and_user_agent() {
    let body = serde_json::json!({
        "duration": 267.0,
        "instrumental": false,
        "hasWordSync": false,
        "syncedLyrics": "[00:12.00]Look at the stars\n[00:16.00]Shine\n",
        "lyricsfile": ""
    })
    .to_string();
    let provider = LrclibProvider::with_http(ScriptedHttp {
        status: 200,
        body,
        retry_after: None,
        hits: AtomicUsize::new(0),
    });
    let payload = provider.fetch(&query(), Duration::from_secs(3)).unwrap();
    assert!(payload.body.contains("Look at the stars"));
    assert_eq!(LRCLIB_HOST, "lrclib.net");
}

#[test]
fn lrclib_honours_retry_after_on_429() {
    let provider = LrclibProvider::with_http(ScriptedHttp {
        status: 429,
        body: "{}".into(),
        retry_after: Some(30),
        hits: AtomicUsize::new(0),
    });
    let err = provider
        .fetch(&query(), Duration::from_secs(3))
        .unwrap_err();
    assert!(matches!(err, ProviderError::Unavailable(_)));
    assert!(provider.retry_clock().blocked());
    let second = provider
        .fetch(&query(), Duration::from_secs(3))
        .unwrap_err();
    assert!(matches!(second, ProviderError::Unavailable(_)));
}

struct FakeProvider {
    id: &'static str,
    result: Result<ProviderPayload, ProviderError>,
}

impl LyricsProvider for FakeProvider {
    fn id(&self) -> &'static str {
        self.id
    }
    fn display_name(&self) -> &'static str {
        self.id
    }
    fn fetch(
        &self,
        _query: &LyricsQuery,
        _timeout: Duration,
    ) -> Result<ProviderPayload, ProviderError> {
        self.result.clone()
    }
}

fn temp_dir() -> PathBuf {
    let dir = std::env::temp_dir().join(format!(
        "lyrelight-lyrics-{}-{}",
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
fn registry_enables_disables_and_orders_providers() {
    let a = Arc::new(FakeProvider {
        id: "alpha",
        result: Err(ProviderError::NotFound),
    });
    let b = Arc::new(FakeProvider {
        id: "lrclib",
        result: Err(ProviderError::NotFound),
    });
    let mut registry = ProviderRegistry::new(vec![a, b]);
    assert_eq!(registry.list().len(), 2);
    assert!(registry.set_enabled("alpha", false));
    assert!(
        !registry
            .list()
            .iter()
            .find(|p| p.id == "alpha")
            .unwrap()
            .enabled
    );
    assert!(registry.set_order(&["lrclib".into(), "alpha".into()]));
    assert_eq!(registry.list()[0].id, "lrclib");
}

#[test]
fn timeout_falls_through_to_lrclib() {
    let dir = temp_dir();
    let cache = LyricsCache::open(dir.join("cache.sqlite")).unwrap();
    let failing = Arc::new(FakeProvider {
        id: "spotify-stub",
        result: Err(ProviderError::Timeout),
    });
    let lrclib = Arc::new(FakeProvider {
        id: "lrclib",
        result: Ok(ProviderPayload {
            body: "[00:01.00]From LRCLIB\n".into(),
            provider_id: "lrclib".into(),
        }),
    });
    let local = Arc::new(LocalFolderProvider::new(dir.join("empty-local")));
    std::fs::create_dir_all(dir.join("empty-local")).unwrap();
    let service =
        LyricsService::with_providers(cache, dir.join("empty-local"), vec![local, failing, lrclib]);
    let document = service.fetch(&query()).expect("fallthrough");
    assert_eq!(document.provider_id, "lrclib");
    assert!(document.lines[0].text.contains("From LRCLIB"));
}

#[test]
fn matching_local_file_wins_over_lrclib() {
    let dir = temp_dir();
    let local_dir = dir.join("local");
    std::fs::create_dir_all(&local_dir).unwrap();
    std::fs::write(
        local_dir.join("Coldplay - Yellow.lrc"),
        "[00:01.00]From the local folder\n",
    )
    .unwrap();
    let cache = LyricsCache::open(dir.join("cache.sqlite")).unwrap();
    let lrclib = Arc::new(FakeProvider {
        id: "lrclib",
        result: Ok(ProviderPayload {
            body: "[00:01.00]From LRCLIB\n".into(),
            provider_id: "lrclib".into(),
        }),
    });
    let local = Arc::new(LocalFolderProvider::new(&local_dir));
    let service = LyricsService::with_providers(cache, local_dir, vec![local, lrclib]);
    let document = service.fetch(&query()).unwrap();
    assert_eq!(document.provider_id, "local-lrc");
    assert!(document.lines[0].text.contains("local folder"));
}

#[test]
fn cache_serves_a_track_when_providers_fail() {
    let dir = temp_dir();
    let cache = LyricsCache::open(dir.join("cache.sqlite")).unwrap();
    cache
        .put(&query(), "lrclib", "[00:01.00]Cached line\n")
        .unwrap();
    let lrclib = Arc::new(FakeProvider {
        id: "lrclib",
        result: Err(ProviderError::Unavailable("offline".into())),
    });
    let local_dir = dir.join("empty-local");
    std::fs::create_dir_all(&local_dir).unwrap();
    let local = Arc::new(LocalFolderProvider::new(&local_dir));
    let service = LyricsService::with_providers(cache, local_dir, vec![local, lrclib]);
    let document = service.fetch(&query()).unwrap();
    assert_eq!(document.lines[0].text, "Cached line");
}

#[test]
fn lrclib_unavailable_does_not_panic_and_checklist_names_the_failure() {
    let dir = temp_dir();
    let cache = LyricsCache::open(dir.join("cache.sqlite")).unwrap();
    let lrclib = Arc::new(FakeProvider {
        id: "lrclib",
        result: Err(ProviderError::Timeout),
    });
    let local_dir = dir.join("empty-local");
    std::fs::create_dir_all(&local_dir).unwrap();
    let local = Arc::new(LocalFolderProvider::new(&local_dir));
    let service = LyricsService::with_providers(cache, local_dir, vec![local, lrclib]);
    let err = service.fetch(&query()).unwrap_err();
    let _ = err;
    let row = lyrics_checklist_row(&service.status());
    assert_eq!(row.tone, LyricsChecklistTone::Red);
    assert!(row.detail.to_lowercase().contains("lrclib") || row.detail.contains("Timeout"));
}

#[test]
fn hanging_provider_times_out_at_three_seconds_and_falls_through() {
    struct SlowProvider;
    impl LyricsProvider for SlowProvider {
        fn id(&self) -> &'static str {
            "slow"
        }
        fn display_name(&self) -> &'static str {
            "slow"
        }
        fn fetch(
            &self,
            _query: &LyricsQuery,
            _timeout: Duration,
        ) -> Result<ProviderPayload, ProviderError> {
            std::thread::sleep(Duration::from_secs(4));
            Err(ProviderError::Unavailable("late".into()))
        }
    }

    let dir = temp_dir();
    let cache = LyricsCache::open(dir.join("cache.sqlite")).unwrap();
    let slow = Arc::new(SlowProvider);
    let lrclib = Arc::new(FakeProvider {
        id: "lrclib",
        result: Ok(ProviderPayload {
            body: "[00:01.00]After timeout\n".into(),
            provider_id: "lrclib".into(),
        }),
    });
    let local_dir = dir.join("empty-local");
    std::fs::create_dir_all(&local_dir).unwrap();
    let local = Arc::new(LocalFolderProvider::new(&local_dir));
    let service = LyricsService::with_providers(cache, local_dir, vec![local, slow, lrclib]);
    let started = std::time::Instant::now();
    let document = service.fetch(&query()).expect("fallthrough after timeout");
    let elapsed = started.elapsed();
    assert!(
        elapsed >= Duration::from_secs(3) && elapsed < Duration::from_secs(6),
        "3 s timeout, got {elapsed:?}"
    );
    assert_eq!(document.provider_id, "lrclib");
}

/// Spotify metadata for 藍二乗: Japanese album `藍二乗`, duration 248452 ms.
/// `/api/get` with that album returns an unsynced record. Title and artist
/// alone return the 246 s album cut, which fails the ±2 s gate.
struct AinijouHttp {
    hits: AtomicUsize,
}

impl HttpGet for AinijouHttp {
    fn get(
        &self,
        url: &str,
        user_agent: &str,
        _timeout: Duration,
    ) -> Result<HttpResponse, ProviderError> {
        self.hits.fetch_add(1, Ordering::SeqCst);
        assert!(url.starts_with("https://lrclib.net/api/"));
        assert!(user_agent.starts_with("Lyrelight/"));
        if url.contains("/api/search?") {
            assert!(url.contains("track_name="));
            assert!(url.contains("artist_name="));
            let body = serde_json::json!([
                {
                    "id": 11261875,
                    "trackName": "藍二乗",
                    "artistName": "ヨルシカ",
                    "albumName": "藍二乗",
                    "duration": 248.0,
                    "instrumental": false,
                    "hasWordSync": false,
                    "syncedLyrics": null,
                    "lyricsfile": "version: '1.0'\nlines: []\nplain: |-\n  変わらない風景\n"
                },
                {
                    "id": 1071644,
                    "trackName": "藍二乗",
                    "artistName": "ヨルシカ",
                    "albumName": "だから僕は音楽を辞めた",
                    "duration": 246.0,
                    "instrumental": false,
                    "hasWordSync": false,
                    "syncedLyrics": "[00:00.41]album cut\n",
                    "lyricsfile": ""
                },
                {
                    "id": 22994144,
                    "trackName": "藍二乗",
                    "artistName": "ヨルシカ",
                    "albumName": "藍二乗 - Single",
                    "duration": 248.523175,
                    "instrumental": false,
                    "hasWordSync": false,
                    "syncedLyrics": "[00:00.55]変わらない風景 浅い正午\n",
                    "lyricsfile": ""
                }
            ])
            .to_string();
            return Ok(HttpResponse {
                status: 200,
                retry_after_secs: None,
                body,
            });
        }
        assert!(url.starts_with("https://lrclib.net/api/get?"));
        if url.contains("album_name=") {
            let body = serde_json::json!({
                "id": 11261875,
                "trackName": "藍二乗",
                "artistName": "ヨルシカ",
                "albumName": "藍二乗",
                "duration": 248.0,
                "instrumental": false,
                "hasWordSync": false,
                "syncedLyrics": null,
                "plainLyrics": "変わらない風景",
                "lyricsfile": "version: '1.0'\nlines: []\nplain: |-\n  変わらない風景\n"
            })
            .to_string();
            return Ok(HttpResponse {
                status: 200,
                retry_after_secs: None,
                body,
            });
        }
        let body = serde_json::json!({
            "id": 1071644,
            "trackName": "藍二乗",
            "artistName": "ヨルシカ",
            "albumName": "だから僕は音楽を辞めた",
            "duration": 246.0,
            "instrumental": false,
            "hasWordSync": false,
            "syncedLyrics": "[00:00.41]album cut\n",
            "lyricsfile": ""
        })
        .to_string();
        Ok(HttpResponse {
            status: 200,
            retry_after_secs: None,
            body,
        })
    }
}

fn ainijou_query(album: Option<&str>) -> LyricsQuery {
    LyricsQuery {
        title: "藍二乗".into(),
        artist: "ヨルシカ".into(),
        album: album.map(str::to_string),
        duration_ms: Some(248_452),
    }
}

#[test]
fn lrclib_spotify_ainijou_uses_synced_match_within_two_seconds() {
    let provider = LrclibProvider::with_http(AinijouHttp {
        hits: AtomicUsize::new(0),
    });
    let with_album = provider
        .fetch(&ainijou_query(Some("藍二乗")), Duration::from_secs(3))
        .expect("synced single");
    assert!(
        with_album.body.contains("[00:00.55]変わらない風景"),
        "album get returned an unsynced record; lookup must keep a synced ±2 s match, got {}",
        with_album.body
    );
    assert!(!with_album.body.contains("album cut"));

    let without_album = provider
        .fetch(&ainijou_query(None), Duration::from_secs(3))
        .expect("synced single without album");
    assert!(
        without_album.body.contains("[00:00.55]変わらない風景"),
        "title/artist get returned the 246 s cut; ±2 s of 248.452 s must select the synced single, got {}",
        without_album.body
    );
}

#[test]
fn lrclib_rejects_duration_outside_two_seconds() {
    let body = serde_json::json!({
        "duration": 280.0,
        "instrumental": false,
        "hasWordSync": false,
        "syncedLyrics": "[00:12.00]Look at the stars\n",
        "lyricsfile": ""
    })
    .to_string();
    let provider = LrclibProvider::with_http(ScriptedHttp {
        status: 200,
        body,
        retry_after: None,
        hits: AtomicUsize::new(0),
    });
    let err = provider
        .fetch(&query(), Duration::from_secs(3))
        .unwrap_err();
    assert_eq!(err, ProviderError::NotFound);
}

#[test]
fn retry_after_parses_seconds_and_http_date() {
    assert_eq!(parse_retry_after("30"), Some(30));
    let remaining = parse_retry_after("Wed, 21 Oct 2099 07:28:00 GMT").unwrap();
    assert!(remaining > 0);
}

#[test]
fn s5a_mai_yamok_and_punctuation_stay_with_the_word() {
    let attached = segment_line("ผ่าน ๆ");
    assert!(
        attached.iter().any(|token| token.text.contains('ๆ')),
        "got {attached:?}"
    );
    let reconstructed: String = segment_line("(Look, stars!)")
        .into_iter()
        .map(|token| token.text)
        .collect();
    assert_eq!(reconstructed, "(Look, stars!)");
}

#[test]
fn adding_a_provider_is_registry_only() {
    let extra = Arc::new(FakeProvider {
        id: "future-provider",
        result: Err(ProviderError::NotFound),
    });
    let mut registry = ProviderRegistry::new(vec![extra]);
    registry.register(
        Arc::new(FakeProvider {
            id: "another",
            result: Err(ProviderError::NotFound),
        }),
        true,
    );
    assert!(registry.list().iter().any(|info| info.id == "another"));
}
