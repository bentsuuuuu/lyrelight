//! Provider registry: enable, disable, and order (FR-LY-01, FR-LY-08).

use super::local::LOCAL_PROVIDER_ID;
use super::lrclib::LRCLIB_PROVIDER_ID;
use super::provider::LyricsProvider;
use std::sync::Arc;

/// Default v1 order: local folder first, LRCLIB last.
pub const DEFAULT_PROVIDER_ORDER: [&str; 2] = [LOCAL_PROVIDER_ID, LRCLIB_PROVIDER_ID];

/// One row in the UniFFI provider list.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ProviderInfo {
    pub id: String,
    pub display_name: String,
    pub enabled: bool,
}

struct Slot {
    provider: Arc<dyn LyricsProvider>,
    enabled: bool,
}

/// Ordered list of lyrics providers.
pub struct ProviderRegistry {
    slots: Vec<Slot>,
}

impl ProviderRegistry {
    pub fn new(providers: Vec<Arc<dyn LyricsProvider>>) -> Self {
        let mut registry = Self { slots: Vec::new() };
        for id in DEFAULT_PROVIDER_ORDER {
            if let Some(provider) = providers.iter().find(|provider| provider.id() == id) {
                registry.register(provider.clone(), true);
            }
        }
        for provider in providers {
            if !registry
                .slots
                .iter()
                .any(|slot| slot.provider.id() == provider.id())
            {
                registry.register(provider, true);
            }
        }
        registry
    }

    /// Add a provider without editing unrelated core modules.
    pub fn register(&mut self, provider: Arc<dyn LyricsProvider>, enabled: bool) {
        if self
            .slots
            .iter()
            .any(|slot| slot.provider.id() == provider.id())
        {
            return;
        }
        self.slots.push(Slot { provider, enabled });
    }

    pub fn list(&self) -> Vec<ProviderInfo> {
        self.slots
            .iter()
            .map(|slot| ProviderInfo {
                id: slot.provider.id().to_string(),
                display_name: slot.provider.display_name().to_string(),
                enabled: slot.enabled,
            })
            .collect()
    }

    pub fn set_enabled(&mut self, id: &str, enabled: bool) -> bool {
        if let Some(slot) = self.slots.iter_mut().find(|slot| slot.provider.id() == id) {
            slot.enabled = enabled;
            true
        } else {
            false
        }
    }

    pub fn set_order(&mut self, ids: &[String]) -> bool {
        if ids.len() != self.slots.len() {
            return false;
        }
        let mut next = Vec::new();
        for id in ids {
            let Some(index) = self.slots.iter().position(|slot| slot.provider.id() == id) else {
                return false;
            };
            next.push(Slot {
                provider: self.slots[index].provider.clone(),
                enabled: self.slots[index].enabled,
            });
        }
        self.slots = next;
        true
    }

    pub fn enabled_in_order(&self) -> Vec<Arc<dyn LyricsProvider>> {
        self.slots
            .iter()
            .filter(|slot| slot.enabled)
            .map(|slot| slot.provider.clone())
            .collect()
    }

    /// Enabled providers, with LRCLIB forced to the end of fallthrough.
    pub fn fallthrough_order(&self) -> Vec<Arc<dyn LyricsProvider>> {
        let mut ordered = self.enabled_in_order();
        if let Some(index) = ordered
            .iter()
            .position(|provider| provider.id() == LRCLIB_PROVIDER_ID)
        {
            let lrclib = ordered.remove(index);
            ordered.push(lrclib);
        }
        ordered
    }
}
