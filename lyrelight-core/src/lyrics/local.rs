//! Local LRC / ELRC folder provider (FR-LY-06). A matching file wins.

use super::model::LyricsQuery;
use super::provider::{LyricsProvider, ProviderError, ProviderPayload};
use std::path::{Path, PathBuf};
use std::time::Duration;

pub const LOCAL_PROVIDER_ID: &str = "local-lrc";

/// Reads `.lrc` and `.elrc` files from a user folder.
pub struct LocalFolderProvider {
    folder: PathBuf,
}

impl LocalFolderProvider {
    pub fn new(folder: impl Into<PathBuf>) -> Self {
        Self {
            folder: folder.into(),
        }
    }

    pub fn folder(&self) -> &Path {
        &self.folder
    }
}

impl LyricsProvider for LocalFolderProvider {
    fn id(&self) -> &'static str {
        LOCAL_PROVIDER_ID
    }

    fn display_name(&self) -> &'static str {
        "Local LRC"
    }

    fn fetch(
        &self,
        query: &LyricsQuery,
        _timeout: Duration,
    ) -> Result<ProviderPayload, ProviderError> {
        let path = find_matching_file(&self.folder, query).ok_or(ProviderError::NotFound)?;
        let body = std::fs::read_to_string(&path)
            .map_err(|err| ProviderError::Unavailable(err.to_string()))?;
        Ok(ProviderPayload {
            body,
            provider_id: LOCAL_PROVIDER_ID.to_string(),
        })
    }
}

/// Filename match: `Artist - Title.lrc` / `.elrc`, or tags inside the file.
pub fn find_matching_file(folder: &Path, query: &LyricsQuery) -> Option<PathBuf> {
    let entries = std::fs::read_dir(folder).ok()?;
    let title = normalize(&query.title);
    let artist = normalize(&query.artist);
    let mut tag_match = None;
    for entry in entries.flatten() {
        let path = entry.path();
        let ext = path
            .extension()
            .and_then(|ext| ext.to_str())
            .unwrap_or("")
            .to_ascii_lowercase();
        if ext != "lrc" && ext != "elrc" {
            continue;
        }
        let stem = path
            .file_stem()
            .and_then(|stem| stem.to_str())
            .unwrap_or("");
        let stem_norm = normalize(stem);
        if stem_norm == format!("{artist} - {title}")
            || stem_norm == format!("{artist}-{title}")
            || stem_norm == title
        {
            return Some(path);
        }
        if tag_match.is_none() {
            if let Ok(body) = std::fs::read_to_string(&path) {
                if file_tags_match(&body, &title, &artist) {
                    tag_match = Some(path);
                }
            }
        }
    }
    tag_match
}

fn file_tags_match(body: &str, title: &str, artist: &str) -> bool {
    let mut file_title = None;
    let mut file_artist = None;
    for line in body.lines() {
        let line = line.trim();
        if let Some(value) = tag_value(line, "ti") {
            file_title = Some(normalize(&value));
        }
        if let Some(value) = tag_value(line, "ar") {
            file_artist = Some(normalize(&value));
        }
    }
    match (file_title, file_artist) {
        (Some(file_title), Some(file_artist)) => file_title == title && file_artist == artist,
        (Some(file_title), None) => file_title == title,
        _ => false,
    }
}

fn tag_value(line: &str, key: &str) -> Option<String> {
    let prefix = format!("[{key}:");
    let lower = line.to_ascii_lowercase();
    if !lower.starts_with(&prefix) || !line.ends_with(']') {
        return None;
    }
    Some(line[prefix.len()..line.len() - 1].trim().to_string())
}

fn normalize(value: &str) -> String {
    value
        .trim()
        .to_lowercase()
        .chars()
        .filter(|c| c.is_alphanumeric() || c.is_whitespace() || *c == '-')
        .collect::<String>()
        .split_whitespace()
        .collect::<Vec<_>>()
        .join(" ")
}
