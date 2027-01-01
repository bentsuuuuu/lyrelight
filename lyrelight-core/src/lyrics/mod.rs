//! Lyrics providers, parsers, cache, Thai segmentation, and the sync engine.
//!
//! A lyrics provider is a module inside this crate (FR-LY-01). Adding a
//! provider means adding a module and registering it; unrelated core modules
//! stay untouched. Spotify and Apple Music opt-in providers belong to VS-04.

mod cache;
mod estimate;
mod local;
mod lrclib;
mod model;
mod parse;
mod provider;
mod registry;
mod segment;
mod service;
mod sync;

pub use cache::LyricsCache;
pub use estimate::estimate_line_timed_words;
pub use local::LocalFolderProvider;
pub use lrclib::{
    lyrics_user_agent, parse_retry_after, HttpGet, HttpResponse, LrclibProvider, RetryAfterClock,
    LRCLIB_HOST, PROVIDER_TIMEOUT,
};
pub use model::{
    LyricLine, LyricWord, LyricsDocument, LyricsQuery, OverlayFrame, ProviderAttempt,
    ProviderFailure, TimingKind,
};
pub use parse::{detect_lyrics_format, parse_lyrics, LyricsFormat, ParseError};
pub use provider::{document_from_payload, LyricsProvider, ProviderError, ProviderPayload};
pub use registry::{ProviderInfo, ProviderRegistry, DEFAULT_PROVIDER_ORDER};
pub use segment::{segment_line, segment_words, SegmentedToken};
pub use service::{
    lyrics_checklist_row, LyricsChecklistRow, LyricsChecklistTone, LyricsService, LyricsStatus,
};
pub use sync::{current_word_index, interpolate_position_ms, query_document, SyncAnchor};

/// Default lyric style for this slice: L1 Karaoke fill.
pub const DEFAULT_LYRIC_STYLE: &str = "L1";
