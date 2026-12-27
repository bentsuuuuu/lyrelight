#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SPIKE_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
RUST_DIR="$SPIKE_DIR/rust-core"
SWIFT_DIR="$SPIKE_DIR/macos-app"
FIXTURES_DIR="$SPIKE_DIR/fixtures"

OUT_DIR="/tmp/lyrelight-s3-artifacts"
MODE="--bench"
POLL_MS="500"
DURATION="11"
TAKE_SCREENSHOT="1"
EXTRA_ARGS=()

usage() {
  cat << 'EOF'
Usage: run-spike.sh [--bench | --live | --demo-overlay | --probe-players] [options]

Modes:
  --bench           Build Rust+UniFFI+Swift app and run automated PF-04, PF-06, FR-PB-06,
                    and Lyrics-only CPU/RSS benchmark + capture overlay screenshot (default).
  --live            Run HITL mode polling real Spotify & Music.app via ScriptingBridge
                    (prompts for macOS Automation TCC permission if needed).
  --demo-overlay    Display click-through SwiftUI TextRenderer karaoke overlay with local EN+TH ELRC.
  --probe-players   Non-blocking ScriptingBridge + Automation TCC check for Spotify & Music.app.

Options:
  --poll-ms N       Polling interval in ms (default: 500; SRS range 500-1000).
  --duration N      Run duration in seconds for --bench / --demo-overlay (default: 11).
  --out DIR         Output directory for app bundle, logs & screenshots (default: /tmp/lyrelight-s3-artifacts).
  --offline         Skip live LRCLIB network fetches in --bench mode.
  --hide-from-capture  Set NSWindow.sharingType = .none (FR-LD-08).
  --fps N           Overlay TimelineView target FPS (0 = default .animation, e.g. 30 or 60).
  --no-glow         Draw clipped karaoke fill directly without offscreen shadow glow layer.
  --no-screenshot   Skip spawning screencapture during --bench mode for pure CPU sampling.
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --bench|--live|--demo-overlay|--probe-players) MODE="$1"; shift ;;
    --poll-ms) POLL_MS="$2"; shift 2 ;;
    --duration) DURATION="$2"; shift 2 ;;
    --out) OUT_DIR="$2"; shift 2 ;;
    --fps) EXTRA_ARGS+=(--fps "$2"); shift 2 ;;
    --no-screenshot) TAKE_SCREENSHOT="0"; shift ;;
    --offline|--hide-from-capture|--ask-automation|--no-glow) EXTRA_ARGS+=("$1"); shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "Unknown argument: $1" >&2; usage; exit 2 ;;
  esac
done

mkdir -p "$OUT_DIR"
GEN_DIR="$OUT_DIR/generated"
APP_BUNDLE="$OUT_DIR/LyrelightS3Spike.app"
APP_BIN="$APP_BUNDLE/Contents/MacOS/LyrelightS3Spike"
APP_LOG="$OUT_DIR/app.log"
SCREENSHOT="$OUT_DIR/overlay_karaoke.png"

export MACOSX_DEPLOYMENT_TARGET="${MACOSX_DEPLOYMENT_TARGET:-15.0}"
ARCH="$(uname -m)"

echo "==> [1/4] Testing & building Rust core (release, MACOSX_DEPLOYMENT_TARGET=$MACOSX_DEPLOYMENT_TARGET)"
(
  cd "$RUST_DIR"
  cargo test --quiet
  cargo build --release --lib --bin uniffi-bindgen --bin s3-bench
)

LIB_DYLIB="$RUST_DIR/target/release/liblyrelight_s3_core.dylib"
LIB_STATIC="$RUST_DIR/target/release/liblyrelight_s3_core.a"

echo "==> [2/4] Generating Swift bindings via UniFFI"
rm -rf "$GEN_DIR"
mkdir -p "$GEN_DIR"
(
  cd "$RUST_DIR"
  ./target/release/uniffi-bindgen generate \
    --library "$LIB_DYLIB" \
    --language swift \
    --out-dir "$GEN_DIR"
)
ls -la "$GEN_DIR"

echo "==> [3/4] Compiling & ad-hoc signing LyrelightS3Spike.app"
rm -rf "$APP_BUNDLE"
mkdir -p "$APP_BUNDLE/Contents/MacOS"

# Find generated Swift source and modulemap produced by uniffi-bindgen
SWIFT_BINDING="$(find "$GEN_DIR" -maxdepth 1 -name '*.swift' | head -n 1)"
MODULEMAP="$(find "$GEN_DIR" -maxdepth 1 -name '*.modulemap' | head -n 1)"

if [[ -z "$SWIFT_BINDING" || -z "$MODULEMAP" ]]; then
  echo "ERROR: UniFFI did not emit expected .swift / .modulemap in $GEN_DIR" >&2
  exit 1
fi

swiftc \
  -O \
  -swift-version 5 \
  -target "${ARCH}-apple-macosx${MACOSX_DEPLOYMENT_TARGET}" \
  -I "$GEN_DIR" \
  -Xcc "-fmodule-map-file=$MODULEMAP" \
  "$LIB_STATIC" \
  -framework AppKit \
  -framework SwiftUI \
  -framework ScriptingBridge \
  -framework Carbon \
  -framework Security \
  -framework SystemConfiguration \
  "$SWIFT_BINDING" \
  "$SWIFT_DIR/Sources/ScriptingBridgePoller.swift" \
  "$SWIFT_DIR/Sources/LyricsTextRenderer.swift" \
  "$SWIFT_DIR/Sources/OverlayWindow.swift" \
  "$SWIFT_DIR/Sources/main.swift" \
  -o "$APP_BIN"

cat > "$APP_BUNDLE/Contents/Info.plist" << 'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleExecutable</key>
  <string>LyrelightS3Spike</string>
  <key>CFBundleIdentifier</key>
  <string>com.lyrelight.spike.s3-lyrics-sync</string>
  <key>CFBundleName</key>
  <string>LyrelightS3Spike</string>
  <key>CFBundlePackageType</key>
  <string>APPL</string>
  <key>CFBundleShortVersionString</key>
  <string>0.1.0</string>
  <key>CFBundleVersion</key>
  <string>1</string>
  <key>LSUIElement</key>
  <true/>
  <key>NSAppleEventsUsageDescription</key>
  <string>Lyrelight Spike S3 reads the current track and playback position from Spotify and Music.app via ScriptingBridge to synchronize lyrics.</string>
</dict>
</plist>
EOF

codesign --force --sign - "$APP_BUNDLE"
codesign -dvv "$APP_BUNDLE" > "$OUT_DIR/codesign.txt" 2>&1

echo "==> [4/4] Running mode=$MODE (poll_ms=$POLL_MS, log=$APP_LOG)"
CMD=(
  "$APP_BIN"
  "$MODE"
  --fixtures "$FIXTURES_DIR"
  --cache-dir "$OUT_DIR/cache"
  --log "$APP_LOG"
  --poll-ms "$POLL_MS"
  --duration "$DURATION"
)

if [[ "$MODE" == "--bench" && "$TAKE_SCREENSHOT" == "1" ]]; then
  CMD+=(--screenshot "$SCREENSHOT")
fi

if [[ ${#EXTRA_ARGS[@]} -gt 0 ]]; then
  CMD+=("${EXTRA_ARGS[@]}")
fi

"${CMD[@]}"
echo "==> Done. Artifacts in $OUT_DIR"
