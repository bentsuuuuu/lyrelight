//! UniFFI wrappers around the lyrics service.

use lyrelight_core::lyrics as core;
use std::path::PathBuf;
use std::sync::Arc;

/// One lyrics provider in the settings list.
#[derive(Clone, Debug, PartialEq, Eq, uniffi::Record)]
pub struct LyricsProviderInfo {
    pub id: String,
    pub display_name: String,
    pub enabled: bool,
}

impl From<core::ProviderInfo> for LyricsProviderInfo {
    fn from(value: core::ProviderInfo) -> Self {
        Self {
            id: value.id,
            display_name: value.display_name,
            enabled: value.enabled,
        }
    }
}

/// Track identity for a lyrics fetch.
#[derive(Clone, Debug, PartialEq, Eq, uniffi::Record)]
pub struct LyricsQuery {
    pub title: String,
    pub artist: String,
    pub album: Option<String>,
    pub duration_ms: Option<u64>,
}

impl From<LyricsQuery> for core::LyricsQuery {
    fn from(value: LyricsQuery) -> Self {
        core::LyricsQuery {
            title: value.title,
            artist: value.artist,
            album: value.album,
            duration_ms: value.duration_ms,
        }
    }
}

/// One karaoke word on the overlay.
#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct OverlayWord {
    pub text: String,
    pub start_ms: u64,
    pub end_ms: u64,
}

/// Overlay snapshot at one playback position.
#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct OverlayFrame {
    pub line_text: String,
    pub words: Vec<OverlayWord>,
    pub word_index: Option<u32>,
    pub fill: f64,
    pub estimated: bool,
    pub agent: Option<String>,
    pub background_text: Option<String>,
    pub has_lyrics: bool,
}

impl From<core::OverlayFrame> for OverlayFrame {
    fn from(value: core::OverlayFrame) -> Self {
        OverlayFrame {
            has_lyrics: !value.line_text.is_empty(),
            line_text: value.line_text,
            words: value
                .words
                .into_iter()
                .map(|word| OverlayWord {
                    text: word.text,
                    start_ms: word.start_ms,
                    end_ms: word.end_ms,
                })
                .collect(),
            word_index: value.word_index.map(|index| index as u32),
            fill: value.fill,
            estimated: value.estimated,
            agent: value.agent,
            background_text: value.background_text,
        }
    }
}

/// Checklist row for the lyrics provider.
#[derive(Clone, Debug, PartialEq, Eq, uniffi::Record)]
pub struct LyricsChecklistRow {
    pub title: String,
    pub detail: String,
    pub tone: LyricsChecklistTone,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, uniffi::Enum)]
pub enum LyricsChecklistTone {
    Green,
    Amber,
    Red,
}

impl From<core::LyricsChecklistRow> for LyricsChecklistRow {
    fn from(value: core::LyricsChecklistRow) -> Self {
        LyricsChecklistRow {
            title: value.title,
            detail: value.detail,
            tone: match value.tone {
                core::LyricsChecklistTone::Green => LyricsChecklistTone::Green,
                core::LyricsChecklistTone::Amber => LyricsChecklistTone::Amber,
                core::LyricsChecklistTone::Red => LyricsChecklistTone::Red,
            },
        }
    }
}

/// Result of one fetch. Failures stay in `checklist` so the overlay is not crashed.
#[derive(Clone, Debug, PartialEq, Eq, uniffi::Record)]
pub struct LyricsFetchResult {
    pub loaded: bool,
    pub provider_id: Option<String>,
    pub estimated: bool,
    pub checklist: LyricsChecklistRow,
}

/// Lyrics service exported to Swift.
#[derive(uniffi::Object)]
pub struct LyricsEngine {
    inner: core::LyricsService,
}

#[uniffi::export]
impl LyricsEngine {
    #[uniffi::constructor]
    pub fn new(cache_path: String, local_folder: String) -> Arc<Self> {
        let cache_path = PathBuf::from(cache_path);
        let local_folder = PathBuf::from(local_folder);
        let inner =
            core::LyricsService::open(cache_path, local_folder.clone()).unwrap_or_else(|_| {
                let fallback = std::env::temp_dir().join("lyrelight-lyrics-cache.sqlite");
                core::LyricsService::open(fallback, local_folder).expect("lyrics cache fallback")
            });
        Arc::new(Self { inner })
    }

    pub fn providers(&self) -> Vec<LyricsProviderInfo> {
        self.inner.providers().into_iter().map(Into::into).collect()
    }

    pub fn set_provider_enabled(&self, id: String, enabled: bool) -> bool {
        self.inner.set_provider_enabled(&id, enabled)
    }

    pub fn set_provider_order(&self, ids: Vec<String>) -> bool {
        self.inner.set_provider_order(ids)
    }

    pub fn set_local_folder(&self, folder: String) {
        self.inner.set_local_folder(PathBuf::from(folder));
    }

    pub fn local_folder(&self) -> String {
        self.inner.local_folder().to_string_lossy().into_owned()
    }

    pub fn fetch(&self, query: LyricsQuery) -> LyricsFetchResult {
        match self.inner.fetch(&query.into()) {
            Ok(document) => LyricsFetchResult {
                loaded: true,
                provider_id: Some(document.provider_id),
                estimated: document.estimated,
                checklist: core::lyrics_checklist_row(&self.inner.status()).into(),
            },
            Err(_) => LyricsFetchResult {
                loaded: false,
                provider_id: None,
                estimated: false,
                checklist: core::lyrics_checklist_row(&self.inner.status()).into(),
            },
        }
    }

    pub fn query_at(&self, position_ms: f64) -> OverlayFrame {
        self.inner.query_at(position_ms).into()
    }

    pub fn clear(&self) {
        self.inner.clear();
    }

    pub fn checklist(&self) -> LyricsChecklistRow {
        core::lyrics_checklist_row(&self.inner.status()).into()
    }
}

/// Default lyric style for VS-02.
#[uniffi::export]
pub fn default_lyric_style() -> String {
    core::DEFAULT_LYRIC_STYLE.to_string()
}

/// Lyrics fetch host list for NFR-PV-02.
#[uniffi::export]
pub fn lyrics_fetch_hosts() -> Vec<String> {
    vec![core::LRCLIB_HOST.to_string()]
}

/// Provider timeout used for fallthrough (FR-LY-08).
#[uniffi::export]
pub fn lyrics_provider_timeout_ms() -> u64 {
    core::PROVIDER_TIMEOUT.as_millis() as u64
}
