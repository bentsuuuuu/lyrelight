use std::fs;
use std::path::{Path, PathBuf};
use std::sync::Mutex;
use std::time::{Duration, Instant};

use serde::Deserialize;

use crate::model::{normalize_token, LyricsDocument, LyricsError, LyricsSource, TrackQuery};
use crate::parser::{parse_lrc_or_elrc, parse_lrclib_lyricsfile};

pub const USER_AGENT: &str = "Lyrelight/0.1.0-spike-s3 (https://github.com/bentsuuuuu/lyrelight)";

/// Provider trait shaping the v1 lyrics provider plugin contract (FR-LY-01).
pub trait LyricsProvider: Send + Sync {
    fn name(&self) -> &str;
    fn fetch(&self, query: &TrackQuery) -> Result<Option<LyricsDocument>, LyricsError>;
}

/// Scans a local folder for `.elrc` (preferred) and `.lrc` files matching artist + title.
pub struct LocalFolderProvider {
    folder: PathBuf,
}

impl LocalFolderProvider {
    pub fn new(folder: impl AsRef<Path>) -> Self {
        Self {
            folder: folder.as_ref().to_path_buf(),
        }
    }

    fn candidate_score(stem_norm: &str, artist_norm: &str, title_norm: &str, is_elrc: bool) -> u32 {
        let mut score = 0u32;
        let combined_at = format!("{artist_norm} {title_norm}");
        let combined_ta = format!("{title_norm} {artist_norm}");

        if !artist_norm.is_empty() && !title_norm.is_empty() {
            if stem_norm == combined_at || stem_norm == combined_ta {
                score = 100;
            } else if stem_norm.contains(artist_norm) && stem_norm.contains(title_norm) {
                score = 80;
            }
        }
        if score == 0 && !title_norm.is_empty() && stem_norm == title_norm {
            score = 60;
        }
        if score > 0 && is_elrc {
            score += 10;
        }
        score
    }
}

impl LyricsProvider for LocalFolderProvider {
    fn name(&self) -> &str {
        "local-lrc"
    }

    fn fetch(&self, query: &TrackQuery) -> Result<Option<LyricsDocument>, LyricsError> {
        if !self.folder.is_dir() {
            return Ok(None);
        }

        let artist_norm = normalize_token(&query.artist);
        let title_norm = normalize_token(&query.title);

        let mut best_by_name: Option<(u32, PathBuf)> = None;
        let mut all_lrc_files: Vec<(bool, PathBuf)> = Vec::new();

        let entries = fs::read_dir(&self.folder).map_err(|e| LyricsError::Io {
            message: format!("failed to scan local lyrics folder {}: {e}", self.folder.display()),
        })?;

        for entry in entries.flatten() {
            let path = entry.path();
            if !path.is_file() {
                continue;
            }
            let Some(ext) = path.extension().and_then(|e| e.to_str()) else {
                continue;
            };
            let ext_lower = ext.to_ascii_lowercase();
            let is_elrc = match ext_lower.as_str() {
                "elrc" => true,
                "lrc" => false,
                _ => continue,
            };

            all_lrc_files.push((is_elrc, path.clone()));

            if let Some(stem) = path.file_stem().and_then(|s| s.to_str()) {
                let stem_norm = normalize_token(stem);
                let score = Self::candidate_score(&stem_norm, &artist_norm, &title_norm, is_elrc);
                if score > 0 && best_by_name.as_ref().map(|(s, _)| score > *s).unwrap_or(true) {
                    best_by_name = Some((score, path));
                }
            }
        }

        if let Some((_, path)) = best_by_name {
            let raw = fs::read_to_string(&path).map_err(|e| LyricsError::Io {
                message: format!("failed to read {}: {e}", path.display()),
            })?;
            let doc = parse_lrc_or_elrc(
                &raw,
                &query.title,
                &query.artist,
                query.duration_ms,
                LyricsSource::LocalFolder,
            )?;
            return Ok(Some(doc));
        }

        // Fallback: inspect `[ar:]` / `[ti:]` metadata headers inside files (prefer `.elrc`).
        all_lrc_files.sort_by_key(|(is_elrc, _)| !*is_elrc);
        for (_, path) in all_lrc_files {
            let Ok(raw) = fs::read_to_string(&path) else {
                continue;
            };
            if let Ok(doc) = parse_lrc_or_elrc(
                &raw,
                &query.title,
                &query.artist,
                query.duration_ms,
                LyricsSource::LocalFolder,
            ) {
                let doc_artist = normalize_token(&doc.artist);
                let doc_title = normalize_token(&doc.title);
                if doc_title == title_norm
                    && (artist_norm.is_empty() || doc_artist == artist_norm)
                {
                    return Ok(Some(doc));
                }
            }
        }

        Ok(None)
    }
}

/// LRCLIB HTTP provider (`https://lrclib.net/api/get` + `/api/search` fallback).
/// Sends an identifying User-Agent and honors Retry-After on 429/503 (issue #3).
pub struct LrclibProvider {
    agent: ureq::Agent,
    base_url: String,
    backoff_until: Mutex<Option<Instant>>,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
struct LrclibRecord {
    track_name: Option<String>,
    artist_name: Option<String>,
    album_name: Option<String>,
    duration: Option<f64>,
    instrumental: Option<bool>,
    has_word_sync: Option<bool>,
    synced_lyrics: Option<String>,
    lyricsfile: Option<String>,
}

impl LrclibProvider {
    pub fn new() -> Self {
        Self::with_base_url("https://lrclib.net")
    }

    pub fn with_base_url(base_url: impl Into<String>) -> Self {
        let agent = ureq::AgentBuilder::new()
            .timeout_connect(Duration::from_secs(4))
            .timeout_read(Duration::from_secs(6))
            .timeout_write(Duration::from_secs(4))
            .user_agent(USER_AGENT)
            .build();
        Self {
            agent,
            base_url: base_url.into().trim_end_matches('/').to_string(),
            backoff_until: Mutex::new(None),
        }
    }

    fn check_backoff(&self) -> Result<(), LyricsError> {
        if let Ok(guard) = self.backoff_until.lock() {
            if let Some(deadline) = *guard {
                let now = Instant::now();
                if deadline > now {
                    return Err(LyricsError::RateLimited {
                        retry_after_ms: deadline.duration_since(now).as_millis() as u64,
                    });
                }
            }
        }
        Ok(())
    }

    fn record_rate_limit(&self, retry_after_header: Option<&str>) -> LyricsError {
        let secs = retry_after_header
            .and_then(|s| s.trim().parse::<u64>().ok())
            .unwrap_or(5)
            .clamp(1, 300);
        let ms = secs * 1_000;
        if let Ok(mut guard) = self.backoff_until.lock() {
            *guard = Some(Instant::now() + Duration::from_millis(ms));
        }
        LyricsError::RateLimited { retry_after_ms: ms }
    }

    fn fetch_exact(&self, query: &TrackQuery) -> Result<Option<LrclibRecord>, LyricsError> {
        let url = format!("{}/api/get", self.base_url);
        let mut req = self
            .agent
            .get(&url)
            .set("User-Agent", USER_AGENT)
            .set("Accept", "application/json")
            .query("artist_name", &query.artist)
            .query("track_name", &query.title);

        if let Some(album) = query.album.as_deref().filter(|s| !s.is_empty()) {
            req = req.query("album_name", album);
        }
        if let Some(dur_ms) = query.duration_ms.filter(|&d| d > 0) {
            let secs = ((dur_ms as f64) / 1000.0).round() as u64;
            req = req.query("duration", &secs.to_string());
        }

        match req.call() {
            Ok(resp) => {
                let record: LrclibRecord = resp.into_json().map_err(|e| LyricsError::Parse {
                    message: format!("invalid JSON from LRCLIB /api/get: {e}"),
                })?;
                Ok(Some(record))
            }
            Err(ureq::Error::Status(404, _)) => Ok(None),
            Err(ureq::Error::Status(429 | 503, resp)) => {
                Err(self.record_rate_limit(resp.header("Retry-After")))
            }
            Err(ureq::Error::Status(code, resp)) => Err(LyricsError::Network {
                message: format!("LRCLIB /api/get HTTP {code}: {}", resp.status_text()),
            }),
            Err(ureq::Error::Transport(t)) => Err(LyricsError::Network {
                message: format!("LRCLIB transport error: {t}"),
            }),
        }
    }

    fn fetch_search(&self, query: &TrackQuery) -> Result<Option<LrclibRecord>, LyricsError> {
        let url = format!("{}/api/search", self.base_url);
        let req = self
            .agent
            .get(&url)
            .set("User-Agent", USER_AGENT)
            .set("Accept", "application/json")
            .query("artist_name", &query.artist)
            .query("track_name", &query.title);

        match req.call() {
            Ok(resp) => {
                let candidates: Vec<LrclibRecord> =
                    resp.into_json().map_err(|e| LyricsError::Parse {
                        message: format!("invalid JSON from LRCLIB /api/search: {e}"),
                    })?;
                Ok(pick_best_candidate(candidates, query.duration_ms))
            }
            Err(ureq::Error::Status(404, _)) => Ok(None),
            Err(ureq::Error::Status(429 | 503, resp)) => {
                Err(self.record_rate_limit(resp.header("Retry-After")))
            }
            Err(ureq::Error::Status(code, resp)) => Err(LyricsError::Network {
                message: format!("LRCLIB /api/search HTTP {code}: {}", resp.status_text()),
            }),
            Err(ureq::Error::Transport(t)) => Err(LyricsError::Network {
                message: format!("LRCLIB search transport error: {t}"),
            }),
        }
    }

    fn record_to_document(
        record: LrclibRecord,
        query: &TrackQuery,
    ) -> Result<Option<LyricsDocument>, LyricsError> {
        if record.instrumental == Some(true) {
            return Ok(None);
        }

        let title = record
            .track_name
            .as_deref()
            .filter(|s| !s.is_empty())
            .unwrap_or(&query.title);
        let artist = record
            .artist_name
            .as_deref()
            .filter(|s| !s.is_empty())
            .unwrap_or(&query.artist);
        let dur_ms = record
            .duration
            .filter(|&d| d > 0.0)
            .map(|d| (d * 1000.0).round() as u64)
            .or(query.duration_ms);

        // Prefer LRCLIB's native word-synced YAML `lyricsfile` when `hasWordSync == true`.
        if record.has_word_sync == Some(true) {
            if let Some(lf) = record.lyricsfile.as_deref().filter(|s| !s.trim().is_empty()) {
                if let Ok(mut doc) =
                    parse_lrclib_lyricsfile(lf, title, artist, dur_ms, LyricsSource::LrclibNetwork)
                {
                    if doc.album.is_none() {
                        doc.album = record.album_name.clone().or_else(|| query.album.clone());
                    }
                    return Ok(Some(doc));
                }
            }
        }

        if let Some(synced) = record
            .synced_lyrics
            .as_deref()
            .filter(|s| !s.trim().is_empty())
        {
            let mut doc =
                parse_lrc_or_elrc(synced, title, artist, dur_ms, LyricsSource::LrclibNetwork)?;
            if doc.album.is_none() {
                doc.album = record.album_name.clone().or_else(|| query.album.clone());
            }
            return Ok(Some(doc));
        }

        Ok(None)
    }
}

impl Default for LrclibProvider {
    fn default() -> Self {
        Self::new()
    }
}

impl LyricsProvider for LrclibProvider {
    fn name(&self) -> &str {
        "lrclib"
    }

    fn fetch(&self, query: &TrackQuery) -> Result<Option<LyricsDocument>, LyricsError> {
        self.check_backoff()?;

        if let Some(record) = self.fetch_exact(query)? {
            if let Some(doc) = Self::record_to_document(record, query)? {
                return Ok(Some(doc));
            }
        }

        if let Some(record) = self.fetch_search(query)? {
            if let Some(doc) = Self::record_to_document(record, query)? {
                return Ok(Some(doc));
            }
        }

        Ok(None)
    }
}

fn pick_best_candidate(
    candidates: Vec<LrclibRecord>,
    target_duration_ms: Option<u64>,
) -> Option<LrclibRecord> {
    let target_s = target_duration_ms.map(|ms| ms as f64 / 1000.0);

    candidates
        .into_iter()
        .filter(|c| {
            c.instrumental != Some(true)
                && (c.synced_lyrics.as_deref().is_some_and(|s| !s.trim().is_empty())
                    || (c.has_word_sync == Some(true)
                        && c.lyricsfile.as_deref().is_some_and(|s| !s.trim().is_empty())))
        })
        .min_by(|a, b| {
            let a_ws = a.has_word_sync == Some(true);
            let b_ws = b.has_word_sync == Some(true);
            let a_diff = target_s
                .and_then(|t| a.duration.map(|d| (d - t).abs()))
                .unwrap_or(0.0);
            let b_diff = target_s
                .and_then(|t| b.duration.map(|d| (d - t).abs()))
                .unwrap_or(0.0);

            // Prefer duration within 15s, then word-sync, then smallest duration delta.
            let a_close = a_diff <= 15.0;
            let b_close = b_diff <= 15.0;
            b_close
                .cmp(&a_close)
                .then_with(|| b_ws.cmp(&a_ws))
                .then_with(|| a_diff.total_cmp(&b_diff))
        })
}
