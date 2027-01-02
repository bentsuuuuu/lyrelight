//! Portable Lyrelight core.
//!
//! Lyrics providers are modules inside this crate (FR-LY-01). Playback
//! selection and the VS-01 checklist live here so Windows core tests can
//! cover them. ScriptingBridge stays in the macOS shell. Glow DSP, the
//! lock-free PCM ring, palette extraction, and glow session policy also
//! live here (C-4). Core Audio and Metal stay in the macOS shell.

pub mod dsp;
pub mod glow;
pub mod now_playing;
pub mod palette;
pub mod ring;

/// Product name shared by the repo, packages, and the macOS app.
pub fn product_name() -> &'static str {
    "Lyrelight"
}

/// Bundle ID prefix decided for v1 (`app.lyrelight`).
pub fn bundle_id_prefix() -> &'static str {
    "app.lyrelight"
}
