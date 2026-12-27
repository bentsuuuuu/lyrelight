use serde::{Deserialize, Serialize};
use thiserror::Error;

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, uniffi::Record)]
pub struct TrackQuery {
    pub artist: String,
    pub title: String,
    pub album: Option<String>,
    pub duration_ms: Option<u64>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, uniffi::Enum)]
pub enum TimingKind {
    WordExact,
    LineEstimated,
    Plain,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, uniffi::Enum)]
pub enum LyricsSource {
    LocalFolder,
    MemoryCache,
    DiskCache,
    LrclibNetwork,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, uniffi::Record)]
pub struct LyricWord {
    pub text: String,
    pub start_ms: u64,
    pub end_ms: u64,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, uniffi::Record)]
pub struct LyricLine {
    pub start_ms: u64,
    pub end_ms: u64,
    pub text: String,
    pub words: Vec<LyricWord>,
    pub is_word_synced: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, uniffi::Record)]
pub struct LyricsDocument {
    pub artist: String,
    pub title: String,
    pub album: Option<String>,
    pub duration_ms: Option<u64>,
    pub offset_ms: i64,
    pub timing_kind: TimingKind,
    pub source: LyricsSource,
    pub lines: Vec<LyricLine>,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct FetchResult {
    pub document: LyricsDocument,
    pub elapsed_us: u64,
    pub provider_name: String,
    pub cache_hit: bool,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum ResyncReason {
    None,
    Initial,
    Pause,
    Resume,
    Seek,
    DriftCorrection,
}

#[derive(Debug, Clone, Copy, PartialEq, uniffi::Record)]
pub struct PlaybackUpdate {
    pub position_ms: f64,
    pub is_playing: bool,
    pub observed_monotonic_ns: u64,
    pub playback_rate: f64,
}

#[derive(Debug, Clone, Copy, PartialEq, uniffi::Record)]
pub struct ResyncReport {
    pub reason: ResyncReason,
    pub drift_ms: f64,
    pub previous_position_ms: f64,
    pub new_position_ms: f64,
    pub processing_us: u64,
}

#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct SyncSnapshot {
    pub position_ms: f64,
    pub is_playing: bool,
    pub active_line_index: Option<u32>,
    pub active_word_index: Option<u32>,
    pub word_progress: f64,
    pub line_progress: f64,
    pub current_line_text: String,
    pub next_line_text: String,
    pub current_words: Vec<LyricWord>,
    pub timing_kind: TimingKind,
    pub query_us: u64,
}

#[derive(Debug, Error, uniffi::Error)]
pub enum LyricsError {
    #[error("lyrics not found for query: {query}")]
    NotFound { query: String },
    #[error("rate limited by provider; retry after {retry_after_ms} ms")]
    RateLimited { retry_after_ms: u64 },
    #[error("network error: {message}")]
    Network { message: String },
    #[error("parse error: {message}")]
    Parse { message: String },
    #[error("io error: {message}")]
    Io { message: String },
}

pub fn normalize_token(input: &str) -> String {
    let mut out = String::with_capacity(input.len());
    let mut prev_space = true;
    for ch in input.chars() {
        if ch.is_alphanumeric() {
            for lower in ch.to_lowercase() {
                out.push(lower);
            }
            prev_space = false;
        } else if !prev_space {
            out.push(' ');
            prev_space = true;
        }
    }
    out.trim().to_string()
}
