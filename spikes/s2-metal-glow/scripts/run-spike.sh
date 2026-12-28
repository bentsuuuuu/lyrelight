#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SPIKE_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
SRC_DIR="$SPIKE_DIR/Sources"

MODE="interactive"
OUT_DIR="/tmp/lyrelight-s2-artifacts"
FPS="60"
PHASE_SECONDS="10"
SIMULATE_DISPLAYS="0"
RENDER_SCALE="1.0"
NOTCH_MODE="mock"
STYLE="g1-pulse"
WINDOW_LEVEL="screensaver"
EXTRA_ARGS=()

usage() {
  cat << 'EOF'
Usage: run-spike.sh [--interactive | --benchmark] [options]

Modes:
  --interactive            Build and launch with menu-bar controls for HITL visual review (default).
  --benchmark              Run automated PF-02 (G1 Pulse & G8 Aurora), PF-03 (silent idle, 0 callbacks),
                           FR-LD-08 (screen-share exclusion), fullscreen/Spaces check, and screenshots.
  --pf02-matrix            Ticket #24: benchmark every frame-driver / frame-rate / lean / skip combination
                           for G1 and G8 on all displays and on one display, plus PF-03 per driver.
                           Writes pf02-matrix.txt with a verdict against --budget (default 2.4% of one core).

Options:
  --out DIR                Artifact output directory (default: /tmp/lyrelight-s2-artifacts).
  --fps N                  Target frame rate in Hz (default: 60).
  --phase-seconds N        Duration of each benchmark phase in seconds (default: 10).
  --simulate-displays N    If attached displays < N, create N panels to benchmark multi-display load (default: 0).
  --render-scale S         Drawable scale factor relative to display backingScaleFactor (default: 1.0).
  --notch MODE             mock | real | off (default: mock).
  --style STYLE            Initial style for interactive mode: g1-pulse | g8-aurora | g1-static.
  --window-level LEVEL     screensaver | statusbar-plus | statusbar (default: screensaver).
  --no-screen-share-check  Skip FR-LD-08 capture check during --benchmark.
  --no-fullscreen-check    Skip fullscreen Space check during --benchmark.
  --no-screenshots         Skip visual screenshot capture during --benchmark.
  --allow-screen-capture   Set sharingType=.readOnly initially (useful for recording demo videos).
  --driver DRIVER          display-link | metal-link | shared-timer (default: display-link).
  --lean                   Reuse the render pass descriptor and sample GPU time on every 8th frame only.
  --skip-epsilon E         Skip frames whose envelope moved less than E since the last rendered frame.
  --max-displays N         Only put panels on the first N displays (default: 0 = all).
  --budget PCT             PF-02 budget for --pf02-matrix, in % of one core (default: 2.4).
EOF
}

RUN_SCREEN_SHARE="1"
RUN_FULLSCREEN="1"
RUN_SCREENSHOTS="1"
RUN_MATRIX="0"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --interactive) MODE="interactive"; shift ;;
    --benchmark) MODE="benchmark"; shift ;;
    --pf02-matrix) MODE="benchmark"; RUN_MATRIX="1"; shift ;;
    --out) OUT_DIR="$2"; shift 2 ;;
    --fps) FPS="$2"; shift 2 ;;
    --phase-seconds) PHASE_SECONDS="$2"; shift 2 ;;
    --simulate-displays) SIMULATE_DISPLAYS="$2"; shift 2 ;;
    --render-scale) RENDER_SCALE="$2"; shift 2 ;;
    --notch) NOTCH_MODE="$2"; shift 2 ;;
    --style) STYLE="$2"; shift 2 ;;
    --window-level) WINDOW_LEVEL="$2"; shift 2 ;;
    --no-screen-share-check) RUN_SCREEN_SHARE="0"; shift ;;
    --no-fullscreen-check) RUN_FULLSCREEN="0"; shift ;;
    --no-screenshots) RUN_SCREENSHOTS="0"; shift ;;
    --allow-screen-capture) EXTRA_ARGS+=("--allow-screen-capture"); shift ;;
    --no-notch-pill) EXTRA_ARGS+=("--no-notch-pill"); shift ;;
    -h|--help) usage; exit 0 ;;
    *) EXTRA_ARGS+=("$1"); shift ;;
  esac
done

mkdir -p "$OUT_DIR"
APP_BUNDLE="$OUT_DIR/LyrelightS2Spike.app"
APP_BIN="$APP_BUNDLE/Contents/MacOS/LyrelightS2Spike"
APP_RES="$APP_BUNDLE/Contents/Resources"
FS_BUNDLE="$OUT_DIR/LyrelightS2FullscreenTarget.app"
FS_BIN="$FS_BUNDLE/Contents/MacOS/LyrelightS2FullscreenTarget"
APP_LOG="$OUT_DIR/app.log"

rm -rf "$APP_BUNDLE" "$FS_BUNDLE"
mkdir -p "$APP_BUNDLE/Contents/MacOS" "$APP_RES" "$FS_BUNDLE/Contents/MacOS"

echo "==> Compiling Metal shaders"
cp "$SRC_DIR/Shaders/GlowShaders.metal" "$APP_RES/GlowShaders.metal"
if xcrun -sdk macosx metal -O2 -c "$SRC_DIR/Shaders/GlowShaders.metal" -o "$OUT_DIR/GlowShaders.air" 2>"$OUT_DIR/metal-compile.log"; then
  xcrun -sdk macosx metallib "$OUT_DIR/GlowShaders.air" -o "$APP_RES/GlowShaders.metallib" 2>>"$OUT_DIR/metal-compile.log"
  echo "    Built precompiled GlowShaders.metallib"
else
  echo "    Note: xcrun metal unavailable; app will compile GlowShaders.metal at runtime via MTLDevice"
fi

echo "==> Building LyrelightS2Spike.app"
swiftc \
  -O \
  -framework AppKit \
  -framework Metal \
  -framework QuartzCore \
  -framework CoreGraphics \
  -framework ImageIO \
  -framework ScreenCaptureKit \
  -framework Foundation \
  "$SRC_DIR/SpikeConfig.swift" \
  "$SRC_DIR/FakeEnvelopeGenerator.swift" \
  "$SRC_DIR/GlowRenderer.swift" \
  "$SRC_DIR/OverlayPanelManager.swift" \
  "$SRC_DIR/ScreenShareVerifier.swift" \
  "$SRC_DIR/BenchmarkRunner.swift" \
  "$SRC_DIR/main.swift" \
  -o "$APP_BIN"

cat > "$APP_BUNDLE/Contents/Info.plist" << 'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleExecutable</key>
  <string>LyrelightS2Spike</string>
  <key>CFBundleIdentifier</key>
  <string>com.lyrelight.spike.s2-metal-glow</string>
  <key>CFBundleName</key>
  <string>LyrelightS2Spike</string>
  <key>CFBundlePackageType</key>
  <string>APPL</string>
  <key>CFBundleShortVersionString</key>
  <string>0.1.0</string>
  <key>CFBundleVersion</key>
  <string>1</string>
  <key>LSUIElement</key>
  <true/>
  <key>NSHighResolutionCapable</key>
  <true/>
</dict>
</plist>
EOF

echo "==> Building LyrelightS2FullscreenTarget.app"
swiftc \
  -O \
  -framework AppKit \
  -framework Foundation \
  "$SRC_DIR/FullscreenTarget.swift" \
  -o "$FS_BIN"

cat > "$FS_BUNDLE/Contents/Info.plist" << 'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleExecutable</key>
  <string>LyrelightS2FullscreenTarget</string>
  <key>CFBundleIdentifier</key>
  <string>com.lyrelight.spike.s2-fullscreen-target</string>
  <key>CFBundleName</key>
  <string>LyrelightS2FullscreenTarget</string>
  <key>CFBundlePackageType</key>
  <string>APPL</string>
  <key>CFBundleShortVersionString</key>
  <string>0.1.0</string>
  <key>CFBundleVersion</key>
  <string>1</string>
  <key>NSHighResolutionCapable</key>
  <true/>
</dict>
</plist>
EOF

echo "==> Ad-hoc signing app bundles"
codesign --force --sign - "$APP_BUNDLE"
codesign --force --sign - "$FS_BUNDLE"

ARGS=(
  "--out" "$OUT_DIR"
  "--log" "$APP_LOG"
  "--fps" "$FPS"
  "--phase-seconds" "$PHASE_SECONDS"
  "--simulate-displays" "$SIMULATE_DISPLAYS"
  "--render-scale" "$RENDER_SCALE"
  "--notch" "$NOTCH_MODE"
  "--style" "$STYLE"
  "--window-level" "$WINDOW_LEVEL"
)

if [[ "$MODE" == "benchmark" ]]; then
  ARGS+=("--benchmark")
  if [[ "$RUN_MATRIX" == "1" ]]; then
    ARGS+=("--pf02-matrix")
  else
    if [[ "$RUN_SCREEN_SHARE" == "1" ]]; then ARGS+=("--verify-screen-share"); fi
    if [[ "$RUN_FULLSCREEN" == "1" ]]; then ARGS+=("--verify-fullscreen"); fi
    if [[ "$RUN_SCREENSHOTS" == "1" ]]; then ARGS+=("--capture-screenshots"); fi
  fi
  if [[ ${#EXTRA_ARGS[@]} -gt 0 ]]; then ARGS+=("${EXTRA_ARGS[@]}"); fi

  echo "==> Running Spike S2 automated benchmark (artifacts: $OUT_DIR)"
  "$APP_BIN" "${ARGS[@]}"
  echo "==> Benchmark complete. Report: $OUT_DIR/report.txt | JSON: $OUT_DIR/metrics.json"
  if [[ "$RUN_MATRIX" == "1" ]]; then echo "    PF-02 matrix: $OUT_DIR/pf02-matrix.txt"; fi
else
  ARGS+=("--interactive")
  if [[ ${#EXTRA_ARGS[@]} -gt 0 ]]; then ARGS+=("${EXTRA_ARGS[@]}"); fi
  echo "==> Launching Spike S2 interactive HITL mode (use the '✦ S2' menu bar item to switch G1/G8, notch, silent idle, FR-LD-08)"
  echo "    Press Ctrl+C to quit. Log: $APP_LOG"
  "$APP_BIN" "${ARGS[@]}"
fi
