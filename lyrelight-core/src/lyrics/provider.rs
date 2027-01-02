//! Lyrics provider seam. Each provider is a module in `lyrelight-core`.

use super::model::{LyricsDocument, LyricsQuery, ProviderFailure};
use std::time::Duration;

/// Raw payload returned by a provider before parsing.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ProviderPayload {
    pub body: String,
    pub provider_id: String,
}

/// Provider failure mapped onto fallthrough.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum ProviderError {
    NotFound,
    Timeout,
    Unavailable(String),
}

impl ProviderError {
    pub fn as_failure(&self) -> ProviderFailure {
        match self {
            ProviderError::NotFound => ProviderFailure::NotFound,
            ProviderError::Timeout => ProviderFailure::Timeout,
            ProviderError::Unavailable(reason) => ProviderFailure::Unavailable(reason.clone()),
        }
    }
}

/// One lyrics provider.
pub trait LyricsProvider: Send + Sync {
    fn id(&self) -> &'static str;
    fn display_name(&self) -> &'static str;
    fn fetch(
        &self,
        query: &LyricsQuery,
        timeout: Duration,
    ) -> Result<ProviderPayload, ProviderError>;
}

/// Parse a provider payload and stamp the provider id.
pub fn document_from_payload(payload: ProviderPayload) -> Result<LyricsDocument, ProviderError> {
    let mut document = super::parse::parse_lyrics(&payload.body)
        .map_err(|err| ProviderError::Unavailable(err.message))?;
    document.provider_id = payload.provider_id;
    super::estimate::prepare_document(&mut document);
    Ok(document)
}
