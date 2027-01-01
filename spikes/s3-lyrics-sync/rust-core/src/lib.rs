pub mod cache;
pub mod model;
pub mod parser;
pub mod provider;
pub mod sync;

use std::sync::Arc;
use std::time::Instant;

use cache::LyricsCache;
use model::{FetchResult, LyricsDocument, LyricsError, LyricsSource, TrackQuery};
use parser::parse_lrc_or_elrc;
use provider::{LocalFolderProvider, LrclibProvider, LyricsProvider};

uniffi::setup_scaffolding!();

/// Orchestrates local-folder LRC/ELRC lookup, two-tier cache (RAM + disk), and LRCLIB network fetches.
#[derive(uniffi::Object)]
pub struct LyricsCoordinator {
    local: Option<LocalFolderProvider>,
    cache: LyricsCache,
    lrclib: LrclibProvider,
}

#[uniffi::export]
impl LyricsCoordinator {
    #[uniffi::constructor]
    pub fn new(local_folder: Option<String>, cache_dir: String) -> Result<Arc<Self>, LyricsError> {
        let local = local_folder
            .filter(|s| !s.trim().is_empty())
            .map(LocalFolderProvider::new);
        let cache = LyricsCache::new(cache_dir)?;
        let lrclib = LrclibProvider::new();
        Ok(Arc::new(Self {
            local,
            cache,
            lrclib,
        }))
    }

    /// Standard lookup chain: Local folder -> Cache (RAM/Disk) -> LRCLIB network (populates cache).
    pub fn fetch_lyrics(&self, query: TrackQuery) -> Result<FetchResult, LyricsError> {
        let start = Instant::now();

        if let Some(local) = self.local.as_ref() {
            if let Some(doc) = local.fetch(&query)? {
                return Ok(FetchResult {
                    document: doc,
                    elapsed_us: start.elapsed().as_micros() as u64,
                    provider_name: local.name().to_string(),
                    cache_hit: false,
                });
            }
        }

        if let Some(doc) = self.cache.get(&query) {
            let provider_name = match doc.source {
                LyricsSource::MemoryCache => "cache-memory",
                _ => "cache-disk",
            };
            return Ok(FetchResult {
                document: doc,
                elapsed_us: start.elapsed().as_micros() as u64,
                provider_name: provider_name.to_string(),
                cache_hit: true,
            });
        }

        if let Some(doc) = self.lrclib.fetch(&query)? {
            let _ = self.cache.put(&query, &doc);
            return Ok(FetchResult {
                document: doc,
                elapsed_us: start.elapsed().as_micros() as u64,
                provider_name: self.lrclib.name().to_string(),
                cache_hit: false,
            });
        }

        Err(LyricsError::NotFound {
            query: format!("{} - {}", query.artist, query.title),
        })
    }

    /// Direct uncached LRCLIB network fetch (writes to cache afterward) for PF-06 network benchmarks.
    pub fn fetch_from_lrclib_uncached(&self, query: TrackQuery) -> Result<FetchResult, LyricsError> {
        let start = Instant::now();
        if let Some(doc) = self.lrclib.fetch(&query)? {
            let _ = self.cache.put(&query, &doc);
            return Ok(FetchResult {
                document: doc,
                elapsed_us: start.elapsed().as_micros() as u64,
                provider_name: self.lrclib.name().to_string(),
                cache_hit: false,
            });
        }
        Err(LyricsError::NotFound {
            query: format!("{} - {}", query.artist, query.title),
        })
    }

    /// Local folder lookup only (bypasses cache & network).
    pub fn fetch_from_local_only(&self, query: TrackQuery) -> Result<FetchResult, LyricsError> {
        let start = Instant::now();
        if let Some(local) = self.local.as_ref() {
            if let Some(doc) = local.fetch(&query)? {
                return Ok(FetchResult {
                    document: doc,
                    elapsed_us: start.elapsed().as_micros() as u64,
                    provider_name: local.name().to_string(),
                    cache_hit: false,
                });
            }
        }
        Err(LyricsError::NotFound {
            query: format!("{} - {}", query.artist, query.title),
        })
    }

    /// Cache lookup only (RAM or Disk depending on whether memory cache was cleared).
    pub fn fetch_from_cache_only(&self, query: TrackQuery) -> Result<FetchResult, LyricsError> {
        let start = Instant::now();
        if let Some(doc) = self.cache.get(&query) {
            let provider_name = match doc.source {
                LyricsSource::MemoryCache => "cache-memory",
                _ => "cache-disk",
            };
            return Ok(FetchResult {
                document: doc,
                elapsed_us: start.elapsed().as_micros() as u64,
                provider_name: provider_name.to_string(),
                cache_hit: true,
            });
        }
        Err(LyricsError::NotFound {
            query: format!("{} - {}", query.artist, query.title),
        })
    }

    pub fn clear_memory_cache(&self) {
        self.cache.clear_memory();
    }

    pub fn clear_all_caches(&self) -> Result<(), LyricsError> {
        self.cache.clear_all()
    }

    pub fn parse_lrc_string(
        &self,
        raw: String,
        title: String,
        artist: String,
    ) -> Result<LyricsDocument, LyricsError> {
        parse_lrc_or_elrc(&raw, &title, &artist, None, LyricsSource::LocalFolder)
    }
}

/// Convenience helper so Swift can verify UniFFI version/connectivity cleanly.
#[uniffi::export]
pub fn core_version() -> String {
    env!("CARGO_PKG_VERSION").to_string()
}
