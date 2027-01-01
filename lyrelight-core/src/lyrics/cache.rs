//! SQLite lyrics cache (FR-LY-09).

use super::model::LyricsQuery;
use rusqlite::{params, Connection, OptionalExtension};
use std::path::{Path, PathBuf};
use std::sync::Mutex;

/// On-disk cache of previously fetched lyrics payloads.
pub struct LyricsCache {
    path: PathBuf,
    conn: Mutex<Connection>,
}

impl LyricsCache {
    pub fn open(path: impl AsRef<Path>) -> Result<Self, String> {
        let path = path.as_ref().to_path_buf();
        if let Some(parent) = path.parent() {
            std::fs::create_dir_all(parent).map_err(|err| err.to_string())?;
        }
        let conn = Connection::open(&path).map_err(|err| err.to_string())?;
        conn.execute_batch(
            "CREATE TABLE IF NOT EXISTS lyrics_cache (
                cache_key TEXT PRIMARY KEY,
                provider_id TEXT NOT NULL,
                payload TEXT NOT NULL,
                stored_at INTEGER NOT NULL
            );",
        )
        .map_err(|err| err.to_string())?;
        Ok(Self {
            path,
            conn: Mutex::new(conn),
        })
    }

    pub fn path(&self) -> &Path {
        &self.path
    }

    pub fn get(&self, query: &LyricsQuery) -> Option<(String, String)> {
        let conn = self.conn.lock().ok()?;
        conn.query_row(
            "SELECT provider_id, payload FROM lyrics_cache WHERE cache_key = ?1",
            params![query.cache_key()],
            |row| Ok((row.get::<_, String>(0)?, row.get::<_, String>(1)?)),
        )
        .optional()
        .ok()
        .flatten()
    }

    pub fn put(&self, query: &LyricsQuery, provider_id: &str, payload: &str) -> Result<(), String> {
        let conn = self.conn.lock().map_err(|err| err.to_string())?;
        conn.execute(
            "INSERT OR REPLACE INTO lyrics_cache (cache_key, provider_id, payload, stored_at)
             VALUES (?1, ?2, ?3, strftime('%s','now'))",
            params![query.cache_key(), provider_id, payload],
        )
        .map_err(|err| err.to_string())?;
        Ok(())
    }
}
