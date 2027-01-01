//! Shared lyrics types used by parsers, providers, and the sync engine.

/// How precise the timestamps on a document are.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum TimingKind {
    /// Provider supplied word or syllable times.
    Word,
    /// Line times only; word times are estimated (FR-LY-13).
    Line,
}

/// One timed word or syllable.
#[derive(Clone, Debug, PartialEq)]
pub struct LyricWord {
    pub text: String,
    pub start_ms: u64,
    pub end_ms: u64,
}

/// One lyric line, optionally tagged as background vocal or a duet agent.
#[derive(Clone, Debug, PartialEq)]
pub struct LyricLine {
    pub start_ms: u64,
    pub end_ms: u64,
    pub text: String,
    pub words: Vec<LyricWord>,
    pub agent: Option<String>,
    pub background: bool,
    /// True when word times were estimated from a line stamp (FR-LY-13).
    pub estimated: bool,
}

/// Parsed lyrics ready for estimation and sync.
#[derive(Clone, Debug, PartialEq)]
pub struct LyricsDocument {
    pub lines: Vec<LyricLine>,
    pub timing: TimingKind,
    pub estimated: bool,
    pub provider_id: String,
}

impl LyricsDocument {
    pub fn is_empty(&self) -> bool {
        self.lines.iter().all(|line| line.text.trim().is_empty())
    }
}

/// Track identity used to look up lyrics.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct LyricsQuery {
    pub title: String,
    pub artist: String,
    pub album: Option<String>,
    pub duration_ms: Option<u64>,
}

impl LyricsQuery {
    pub fn cache_key(&self) -> String {
        let album = self.album.as_deref().unwrap_or("");
        let duration = self.duration_ms.unwrap_or(0);
        format!(
            "{}|{}|{}|{}",
            normalize_key(&self.title),
            normalize_key(&self.artist),
            normalize_key(album),
            duration / 1000
        )
    }
}

fn normalize_key(value: &str) -> String {
    value.trim().to_lowercase()
}

/// Overlay snapshot at one playback position.
#[derive(Clone, Debug, PartialEq)]
pub struct OverlayFrame {
    pub line_index: Option<usize>,
    pub line_text: String,
    pub words: Vec<LyricWord>,
    pub word_index: Option<usize>,
    pub fill: f64,
    pub estimated: bool,
    pub background: bool,
    pub agent: Option<String>,
    pub background_text: Option<String>,
}

/// One provider attempt during fallthrough.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ProviderAttempt {
    pub provider_id: String,
    pub outcome: String,
}

/// Why a provider did not return lyrics.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum ProviderFailure {
    Disabled,
    NotFound,
    Timeout,
    Unavailable(String),
}
