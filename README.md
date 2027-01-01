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

Grant **Automation** for Spotify and Music.app when macOS asks. `AEDeterminePermissionToAutomateTarget` runs off the main thread. Live track-change, artwork, and permission-revoke checks need a Mac with those players.

## Tests

```bash
cargo test -p lyrelight-core
cargo test --workspace
cargo deny check licenses
```

Xcode unit tests cover the popover controller with a fake player source. They do not launch Spotify or Music.app.

## License

Apache-2.0. See `LICENSE` and `THIRD_PARTY_NOTICES.md`.
