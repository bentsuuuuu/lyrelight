use std::collections::HashMap;
use std::fs;
use std::path::{Path, PathBuf};
use std::sync::RwLock;

use crate::model::{normalize_token, LyricsDocument, LyricsError, LyricsSource, TrackQuery};

/// Two-tier lyrics cache: fast in-memory HashMap backed by atomic JSON files on disk.
pub struct LyricsCache {
    dir: PathBuf,
    memory: RwLock<HashMap<String, LyricsDocument>>,
}

impl LyricsCache {
    pub fn new(dir: impl AsRef<Path>) -> Result<Self, LyricsError> {
        let path = dir.as_ref().to_path_buf();
        fs::create_dir_all(&path).map_err(|e| LyricsError::Io {
            message: format!("failed to create cache dir {}: {e}", path.display()),
        })?;
        Ok(Self {
            dir: path,
            memory: RwLock::new(HashMap::new()),
        })
    }

    pub fn cache_key(query: &TrackQuery) -> String {
        let artist = normalize_token(&query.artist);
        let title = normalize_token(&query.title);
        // Bucket duration to 2-second granularity so minor player rounding still hits cache.
        let dur_bucket = query.duration_ms.map(|ms| (ms + 1_000) / 2_000).unwrap_or(0);
        let canonical = format!("{artist}|{title}|{dur_bucket}");
        format!("{:016x}", fnv1a_64(canonical.as_bytes()))
    }

    pub fn get(&self, query: &TrackQuery) -> Option<LyricsDocument> {
        let key = Self::cache_key(query);

        if let Ok(guard) = self.memory.read() {
            if let Some(doc) = guard.get(&key) {
                let mut cloned = doc.clone();
                cloned.source = LyricsSource::MemoryCache;
                return Some(cloned);
            }
        }

        let file_path = self.file_path(&key);
        let bytes = fs::read(&file_path).ok()?;
        let mut doc: LyricsDocument = serde_json::from_slice(&bytes).ok()?;
        doc.source = LyricsSource::DiskCache;

        if let Ok(mut guard) = self.memory.write() {
            guard.insert(key, doc.clone());
        }

        Some(doc)
    }

    pub fn put(&self, query: &TrackQuery, doc: &LyricsDocument) -> Result<(), LyricsError> {
        let key = Self::cache_key(query);
        if let Ok(mut guard) = self.memory.write() {
            guard.insert(key.clone(), doc.clone());
        }

        let bytes = serde_json::to_vec(doc).map_err(|e| LyricsError::Io {
            message: format!("failed to serialize cached lyrics: {e}"),
        })?;

        let target = self.file_path(&key);
        let tmp = self.dir.join(format!(".{key}.tmp"));
        fs::write(&tmp, &bytes).map_err(|e| LyricsError::Io {
            message: format!("failed to write cache temp file {}: {e}", tmp.display()),
        })?;
        fs::rename(&tmp, &target).map_err(|e| LyricsError::Io {
            message: format!("failed to commit cache file {}: {e}", target.display()),
        })?;
        Ok(())
    }

    pub fn clear_memory(&self) {
        if let Ok(mut guard) = self.memory.write() {
            guard.clear();
        }
    }

    pub fn clear_all(&self) -> Result<(), LyricsError> {
        self.clear_memory();
        if self.dir.exists() {
            for entry in fs::read_dir(&self.dir).map_err(|e| LyricsError::Io {
                message: format!("failed to read cache dir {}: {e}", self.dir.display()),
            })? {
                let entry = entry.map_err(|e| LyricsError::Io {
                    message: format!("cache dir entry error: {e}"),
                })?;
                let path = entry.path();
                if path.extension().and_then(|s| s.to_str()) == Some("json") {
                    let _ = fs::remove_file(path);
                }
            }
        }
        Ok(())
    }

    fn file_path(&self, key: &str) -> PathBuf {
        self.dir.join(format!("{key}.json"))
    }
}

fn fnv1a_64(bytes: &[u8]) -> u64 {
    let mut hash: u64 = 0xcbf29ce484222325;
    for &b in bytes {
        hash ^= b as u64;
        hash = hash.wrapping_mul(0x100000001b3);
    }
    hash
}
