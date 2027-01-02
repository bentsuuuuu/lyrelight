# Lyrelight

Menu-bar app that shows the line being sung and lights the screen edge in time with the music.

v1 is a Rust core, UniFFI, and a SwiftUI/Metal macOS shell. Minimum OS is macOS 26.

## Layout

```
lyrelight-core/         portable rlib
lyrelight-ffi/          UniFFI scaffolding and C ABI
tools/uniffi-bindgen/   UniFFI CLI
macos/                  Xcode project for Lyrelight.app
```

One Cargo lockfile lives at the repo root. UniFFI Swift is generated at build time into `macos/Generated/` and is gitignored.

## Build the macOS app

Requires Xcode 26 and Rust 1.88 or newer.

```bash
open macos/Lyrelight.xcodeproj
```

Or from the command line:

```bash
./macos/scripts/generate-uniffi.sh
xcodebuild -project macos/Lyrelight.xcodeproj -scheme Lyrelight -configuration Debug build
```

The app is an accessory process: menu bar, no Dock icon. The menu-bar popover shows the current Spotify or Music.app track, artwork, play/pause, and seek, plus a status checklist. Quit from the popover.

When a Spotify or Music.app track is playing, Lyrelight shows synced lyrics on a click-through overlay in the default **L1 Karaoke fill** style. Lyrics providers are modules inside `lyrelight-core`. The popover can enable, disable, and reorder Local LRC and LRCLIB. A matching `.lrc` / `.elrc` file in the local folder wins. LRCLIB is the last fallback.

Grant **Automation** for Spotify and Music.app when macOS asks. `AEDeterminePermissionToAutomateTarget` runs off the main thread. Live track-change, artwork, permission-revoke, overlay, seek-to-2:00, airplane-mode cache, and Keynote fullscreen checks need a Mac with those players.

## Network hosts (NFR-PV-02)

Default lyrics fetches call only:

- `lrclib.net` — LRCLIB `/api/get`, then `/api/search` when that hit is missing, outside ±2 s, or has no synced lyrics

Artwork is read from Spotify or Music.app on this Mac. There is no telemetry.

## Tests

```bash
cargo test -p lyrelight-core
cargo test --workspace
cargo deny check licenses
```

Xcode unit tests cover the popover controller with a fake player source and the click-through overlay panel flags. They do not launch Spotify, Music.app, or Keynote.

## License

Apache-2.0. See `LICENSE` and `THIRD_PARTY_NOTICES.md`.
