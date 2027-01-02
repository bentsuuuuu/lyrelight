//! Fetch orchestration: local win, cache, 3 s timeout, fallthrough to LRCLIB.

use super::cache::LyricsCache;
use super::estimate::prepare_document;
use super::local::{LocalFolderProvider, LOCAL_PROVIDER_ID};
use super::lrclib::{LrclibProvider, PROVIDER_TIMEOUT};
use super::model::{LyricsDocument, LyricsQuery, OverlayFrame, ProviderAttempt, ProviderFailure};
use super::parse::parse_lyrics;
use super::provider::{document_from_payload, LyricsProvider, ProviderError};
use super::registry::{ProviderInfo, ProviderRegistry};
use super::sync::query_document;
use std::path::PathBuf;
use std::sync::{Arc, Mutex};

/// Last fetch outcome shown on the checklist.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum LyricsStatus {
    Idle,
    Loaded {
        provider_id: String,
        estimated: bool,
    },
    Cached {
        provider_id: String,
    },
    Failed {
        detail: String,
    },
}

/// Checklist row for NFR-RL-01.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct LyricsChecklistRow {
    pub title: String,
    pub detail: String,
    pub tone: LyricsChecklistTone,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum LyricsChecklistTone {
    Green,
    Amber,
    Red,
}

pub fn lyrics_checklist_row(status: &LyricsStatus) -> LyricsChecklistRow {
    match status {
        LyricsStatus::Idle => LyricsChecklistRow {
            title: "Lyrics provider".to_string(),
            detail: "Waiting for a playing track.".to_string(),
            tone: LyricsChecklistTone::Amber,
        },
        LyricsStatus::Loaded {
            provider_id,
            estimated,
        } => LyricsChecklistRow {
            title: "Lyrics provider".to_string(),
            detail: if *estimated {
                format!("Showing lyrics from {provider_id} (estimated word times).")
            } else {
                format!("Showing lyrics from {provider_id}.")
            },
            tone: LyricsChecklistTone::Green,
        },
        LyricsStatus::Cached { provider_id } => LyricsChecklistRow {
            title: "Lyrics provider".to_string(),
            detail: format!("Showing cached lyrics from {provider_id}."),
            tone: LyricsChecklistTone::Green,
        },
        LyricsStatus::Failed { detail } => LyricsChecklistRow {
            title: "Lyrics provider".to_string(),
            detail: detail.clone(),
            tone: LyricsChecklistTone::Red,
        },
    }
}

struct Loaded {
    document: LyricsDocument,
}

/// Stateful lyrics service used by the shell.
pub struct LyricsService {
    registry: Mutex<ProviderRegistry>,
    cache: LyricsCache,
    local_folder: Mutex<PathBuf>,
    current: Mutex<Option<Loaded>>,
    status: Mutex<LyricsStatus>,
    last_attempts: Mutex<Vec<ProviderAttempt>>,
}

impl LyricsService {
    pub fn open(cache_path: PathBuf, local_folder: PathBuf) -> Result<Self, String> {
        let cache = LyricsCache::open(cache_path)?;
        let local = Arc::new(LocalFolderProvider::new(local_folder.clone()));
        let lrclib = Arc::new(LrclibProvider::new());
        Ok(Self::with_providers(
            cache,
            local_folder,
            vec![local, lrclib],
        ))
    }

    pub fn with_providers(
        cache: LyricsCache,
        local_folder: PathBuf,
        providers: Vec<Arc<dyn LyricsProvider>>,
    ) -> Self {
        Self {
            registry: Mutex::new(ProviderRegistry::new(providers)),
            cache,
            local_folder: Mutex::new(local_folder),
            current: Mutex::new(None),
            status: Mutex::new(LyricsStatus::Idle),
            last_attempts: Mutex::new(Vec::new()),
        }
    }

    pub fn providers(&self) -> Vec<ProviderInfo> {
        self.registry.lock().expect("registry").list()
    }

    pub fn set_provider_enabled(&self, id: &str, enabled: bool) -> bool {
        self.registry
            .lock()
            .expect("registry")
            .set_enabled(id, enabled)
    }

    pub fn set_provider_order(&self, ids: Vec<String>) -> bool {
        self.registry.lock().expect("registry").set_order(&ids)
    }

    pub fn set_local_folder(&self, folder: PathBuf) {
        *self.local_folder.lock().expect("folder") = folder;
    }

    pub fn local_folder(&self) -> PathBuf {
        self.local_folder.lock().expect("folder").clone()
    }

    pub fn status(&self) -> LyricsStatus {
        self.status.lock().expect("status").clone()
    }

    pub fn last_attempts(&self) -> Vec<ProviderAttempt> {
        self.last_attempts.lock().expect("attempts").clone()
    }

    pub fn current_document(&self) -> Option<LyricsDocument> {
        self.current
            .lock()
            .expect("current")
            .as_ref()
            .map(|loaded| loaded.document.clone())
    }

    pub fn query_at(&self, position_ms: f64) -> OverlayFrame {
        match self.current_document() {
            Some(document) => query_document(&document, position_ms),
            None => OverlayFrame {
                line_index: None,
                line_text: String::new(),
                words: Vec::new(),
                word_index: None,
                fill: 0.0,
                estimated: false,
                background: false,
                agent: None,
                background_text: None,
            },
        }
    }

    pub fn clear(&self) {
        *self.current.lock().expect("current") = None;
        *self.status.lock().expect("status") = LyricsStatus::Idle;
    }

    /// Fetch lyrics for a track. Overlay stays up until this returns.
    pub fn fetch(&self, query: &LyricsQuery) -> Result<LyricsDocument, ProviderFailure> {
        let folder = self.local_folder();
        let registry = self.registry.lock().expect("registry");
        let local_enabled = registry
            .list()
            .iter()
            .find(|info| info.id == LOCAL_PROVIDER_ID)
            .map(|info| info.enabled)
            .unwrap_or(false);
        let providers = registry.fallthrough_order();
        drop(registry);

        let mut attempts = Vec::new();

        if local_enabled {
            let local: Arc<dyn LyricsProvider> = Arc::new(LocalFolderProvider::new(folder));
            match fetch_with_timeout(local, query) {
                Ok(payload) => match document_from_payload(payload.clone()) {
                    Ok(document) => {
                        let _ = self.cache.put(query, LOCAL_PROVIDER_ID, &payload.body);
                        attempts.push(ProviderAttempt {
                            provider_id: LOCAL_PROVIDER_ID.to_string(),
                            outcome: "hit".to_string(),
                        });
                        *self.last_attempts.lock().expect("attempts") = attempts;
                        return Ok(self.store(document, false));
                    }
                    Err(err) => attempts.push(ProviderAttempt {
                        provider_id: LOCAL_PROVIDER_ID.to_string(),
                        outcome: format!("{err:?}"),
                    }),
                },
                Err(ProviderError::NotFound) => attempts.push(ProviderAttempt {
                    provider_id: LOCAL_PROVIDER_ID.to_string(),
                    outcome: "not found".to_string(),
                }),
                Err(err) => attempts.push(ProviderAttempt {
                    provider_id: LOCAL_PROVIDER_ID.to_string(),
                    outcome: format!("{err:?}"),
                }),
            }
        }

        if let Some((provider_id, payload)) = self.cache.get(query) {
            if let Ok(mut document) = parse_lyrics(&payload) {
                document.provider_id = provider_id.clone();
                prepare_document(&mut document);
                attempts.push(ProviderAttempt {
                    provider_id: provider_id.clone(),
                    outcome: "cache".to_string(),
                });
                *self.last_attempts.lock().expect("attempts") = attempts;
                *self.status.lock().expect("status") = LyricsStatus::Cached {
                    provider_id: provider_id.clone(),
                };
                *self.current.lock().expect("current") = Some(Loaded {
                    document: document.clone(),
                });
                return Ok(document);
            }
        }

        let mut last_failure = ProviderFailure::NotFound;
        for provider in providers {
            if provider.id() == LOCAL_PROVIDER_ID {
                continue;
            }
            match fetch_with_timeout(provider.clone(), query) {
                Ok(payload) => match document_from_payload(payload.clone()) {
                    Ok(document) => {
                        let _ = self.cache.put(query, provider.id(), &payload.body);
                        attempts.push(ProviderAttempt {
                            provider_id: provider.id().to_string(),
                            outcome: "hit".to_string(),
                        });
                        *self.last_attempts.lock().expect("attempts") = attempts;
                        return Ok(self.store(document, false));
                    }
                    Err(err) => {
                        last_failure = err.as_failure();
                        attempts.push(ProviderAttempt {
                            provider_id: provider.id().to_string(),
                            outcome: format!("{err:?}"),
                        });
                    }
                },
                Err(err) => {
                    last_failure = err.as_failure();
                    attempts.push(ProviderAttempt {
                        provider_id: provider.id().to_string(),
                        outcome: format!("{err:?}"),
                    });
                }
            }
        }

        let detail = format_failure(&attempts);
        *self.last_attempts.lock().expect("attempts") = attempts;
        *self.status.lock().expect("status") = LyricsStatus::Failed {
            detail: detail.clone(),
        };
        *self.current.lock().expect("current") = None;
        let _ = last_failure;
        Err(ProviderFailure::Unavailable(detail))
    }

    fn store(&self, document: LyricsDocument, from_cache: bool) -> LyricsDocument {
        *self.status.lock().expect("status") = if from_cache {
            LyricsStatus::Cached {
                provider_id: document.provider_id.clone(),
            }
        } else {
            LyricsStatus::Loaded {
                provider_id: document.provider_id.clone(),
                estimated: document.estimated,
            }
        };
        *self.current.lock().expect("current") = Some(Loaded {
            document: document.clone(),
        });
        document
    }
}

fn fetch_with_timeout(
    provider: Arc<dyn LyricsProvider>,
    query: &LyricsQuery,
) -> Result<super::provider::ProviderPayload, ProviderError> {
    let query = query.clone();
    let (tx, rx) = std::sync::mpsc::channel();
    std::thread::spawn(move || {
        let _ = tx.send(provider.fetch(&query, PROVIDER_TIMEOUT));
    });
    match rx.recv_timeout(PROVIDER_TIMEOUT) {
        Ok(result) => result,
        Err(_) => Err(ProviderError::Timeout),
    }
}

fn format_failure(attempts: &[ProviderAttempt]) -> String {
    if attempts.is_empty() {
        return "No lyrics provider returned a match.".to_string();
    }
    let parts: Vec<String> = attempts
        .iter()
        .map(|attempt| format!("{}: {}", attempt.provider_id, attempt.outcome))
        .collect();
    format!("Lyrics unavailable ({})", parts.join("; "))
}
