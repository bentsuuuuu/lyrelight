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

The app is an accessory process: menu bar, no Dock icon. Quit from the menu.

## Tests

```bash
cargo test -p lyrelight-core
cargo deny check licenses
```

## License

Apache-2.0. See `LICENSE` and `THIRD_PARTY_NOTICES.md`.
