//! UniFFI scaffolding and C ABI for the Lyrelight macOS shell.
//!
//! The app links this crate as a staticlib. Bindgen reads metadata from the
//! cdylib. The C ABI is the Core Audio path; UniFFI is the app API.

uniffi::setup_scaffolding!();

mod c_abi;
mod lyrics;
mod now_playing;

pub use c_abi::{lyrelight_c_abi_version, LYRELIGHT_C_ABI_VERSION};
pub use lyrics::{
    default_lyric_style, lyrics_fetch_hosts, lyrics_provider_timeout_ms, LyricsChecklistRow,
    LyricsChecklistTone, LyricsEngine, LyricsFetchResult, LyricsProviderInfo, LyricsQuery,
    OverlayFrame, OverlayWord,
};
pub use now_playing::{
    evaluate_now_playing, interpolated_position_ms, playback_poll_interval_ms,
    AutomationPermission, Checklist, ChecklistRow, ChecklistTone, NowPlayingEvaluation,
    PlaybackEvent, PlayerId, PlayerObservation, TrackSnapshot,
};

/// Product name from the portable core, exported to Swift.
#[uniffi::export]
pub fn product_name() -> String {
    lyrelight_core::product_name().to_string()
}

/// Bundle ID prefix from the portable core, exported to Swift.
#[uniffi::export]
pub fn bundle_id_prefix() -> String {
    lyrelight_core::bundle_id_prefix().to_string()
}
