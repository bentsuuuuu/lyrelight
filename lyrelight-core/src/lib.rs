//! Portable Lyrelight core.
//!
//! Lyrics providers are modules inside this crate (FR-LY-01). This scaffold
//! exposes product identity only; provider modules arrive in later slices.

/// Product name shared by the repo, packages, and the macOS app.
pub fn product_name() -> &'static str {
    "Lyrelight"
}

/// Bundle ID prefix decided for v1 (`app.lyrelight`).
pub fn bundle_id_prefix() -> &'static str {
    "app.lyrelight"
}
