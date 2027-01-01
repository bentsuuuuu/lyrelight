#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SPIKE_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
RUST_DIR="$SPIKE_DIR/rust-dsp"
MACOS_DIR="$SPIKE_DIR/macos-host"

MODE="all"
OUT_DIR="/tmp/lyrelight-s1-artifacts"
DURATION="15"
BUFFER_FRAMES="256"
KICKS="12"
EXTRA_WAV=""
EXTRA_BEATS=""

usage() {
  cat << 'EOF'
Usage: run-spike.sh [--all | --offline-bench | --latency-probe | --live | --recovery-watch | --list-devices]
                    [--out DIR] [--duration SEC] [--buffer-frames N] [--kicks N]
                    [--wav FILE --beats FILE]

  --all             Build Rust + macOS app, run offline Rust tests/bench, then run live latency probe (default).
  --offline-bench   Run Rust unit tests (assert_no_alloc) + beat F-measure & DSP compute benchmark only.
  --latency-probe   Build LyrelightS1Spike.app and run live Core Audio Process Tap loopback latency probe (PF-05).
  --live            Build LyrelightS1Spike.app and capture live system audio (play Spotify/Music.app!) for --duration sec.
  --recovery-watch  Build LyrelightS1Spike.app and watch RL-02 recovery across output-device switch & sleep/wake.
  --list-devices    List Core Audio output devices visible on this Mac.
  --out DIR         Artifact output directory (default: /tmp/lyrelight-s1-artifacts).
  --duration SEC    Capture duration for --live / --recovery-watch (default: 15, or 120 for --recovery-watch).
  --buffer-frames N Requested Core Audio aggregate buffer frame size (default: 256).
  --kicks N         Number of kicks for --latency-probe (default: 12).
  --wav/--beats     Optional external WAV + .beats file to evaluate in --offline-bench.
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --all) MODE="all"; shift ;;
    --offline-bench) MODE="offline-bench"; shift ;;
    --latency-probe) MODE="latency-probe"; shift ;;
    --live) MODE="live"; shift ;;
    --recovery-watch) MODE="recovery-watch"; DURATION="120"; shift ;;
    --list-devices) MODE="list-devices"; shift ;;
    --out) OUT_DIR="$2"; shift 2 ;;
    --duration) DURATION="$2"; shift 2 ;;
    --buffer-frames) BUFFER_FRAMES="$2"; shift 2 ;;
    --kicks) KICKS="$2"; shift 2 ;;
    --wav) EXTRA_WAV="$2"; shift 2 ;;
    --beats) EXTRA_BEATS="$2"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) echo "Unknown arg: $1" >&2; usage; exit 2 ;;
  esac
done

mkdir -p "$OUT_DIR"

echo "==> [1/3] Building & testing Rust DSP core (release, assert_no_alloc armed)"
(
  cd "$RUST_DIR"
  cargo test --release
  cargo build --release --lib --bin lyrelight-s1-bench
)

BENCH_ARGS=()
if [[ -n "$EXTRA_WAV" && -n "$EXTRA_BEATS" ]]; then
  BENCH_ARGS=(--wav "$EXTRA_WAV" --beats "$EXTRA_BEATS")
fi

if [[ "$MODE" == "offline-bench" || "$MODE" == "all" ]]; then
  echo "==> Running offline Rust DSP benchmark & Beat F-measure evaluation"
  "$RUST_DIR/target/release/lyrelight-s1-bench" ${BENCH_ARGS[@]+"${BENCH_ARGS[@]}"} | tee "$OUT_DIR/offline-bench.txt"
  if [[ "$MODE" == "offline-bench" ]]; then
    exit 0
  fi
fi

if [[ "$(uname -s)" != "Darwin" ]]; then
  echo "ERROR: macOS Core Audio Process Tap modes require Darwin/macOS (current OS: $(uname -s))." >&2
  exit 1
fi

APP_BUNDLE="$OUT_DIR/LyrelightS1Spike.app"
APP_BIN="$APP_BUNDLE/Contents/MacOS/LyrelightS1Spike"
BRIDGING_HEADER="$OUT_DIR/LyrelightS1Bridging.h"
RT_OBJ="$OUT_DIR/rt_ioproc.o"

rm -rf "$APP_BUNDLE"
mkdir -p "$APP_BUNDLE/Contents/MacOS"

echo "==> [2/3] Compiling pure-C RT IOProc (rt_ioproc.c)"
clang \
  -O2 \
  -std=c11 \
  -Wall -Wextra -Werror \
  -I"$RUST_DIR/include" \
  -I"$MACOS_DIR/Sources" \
  -c "$MACOS_DIR/Sources/rt_ioproc.c" \
  -o "$RT_OBJ"

cat > "$BRIDGING_HEADER" << EOF
#include "$RUST_DIR/include/lyrelight_s1_dsp.h"
#include "$MACOS_DIR/Sources/rt_ioproc.h"
EOF

echo "==> [3/3] Compiling & ad-hoc signing LyrelightS1Spike.app"
swiftc \
  -O \
  -import-objc-header "$BRIDGING_HEADER" \
  -I"$RUST_DIR/include" \
  -I"$MACOS_DIR/Sources" \
  -framework AppKit \
  -framework CoreAudio \
  -framework Foundation \
  "$MACOS_DIR/Sources/ProcessTapManager.swift" \
  "$MACOS_DIR/Sources/ImpulseEmitter.swift" \
  "$MACOS_DIR/Sources/main.swift" \
  "$RT_OBJ" \
  "$RUST_DIR/target/release/liblyrelight_s1_dsp.a" \
  -o "$APP_BIN"

cat > "$APP_BUNDLE/Contents/Info.plist" << 'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleExecutable</key>
  <string>LyrelightS1Spike</string>
  <key>CFBundleIdentifier</key>
  <string>com.lyrelight.spike.s1-audio-dsp</string>
  <key>CFBundleName</key>
  <string>LyrelightS1Spike</string>
  <key>CFBundlePackageType</key>
  <string>APPL</string>
  <key>CFBundleShortVersionString</key>
  <string>0.1.0</string>
  <key>CFBundleVersion</key>
  <string>1</string>
  <key>LSUIElement</key>
  <true/>
  <key>NSAudioCaptureUsageDescription</key>
  <string>Lyrelight Spike S1 captures system audio via a Core Audio Process Tap to measure audio-to-envelope latency, CPU usage, and beat detection accuracy.</string>
</dict>
</plist>
EOF

codesign --force --sign - "$APP_BUNDLE"
codesign -dvv "$APP_BUNDLE" > "$OUT_DIR/codesign.txt" 2>&1

{
  echo "=== Environment ==="
  sw_vers
  sysctl -n machdep.cpu.brand_string 2>/dev/null || true
  sysctl hw.model hw.ncpu hw.memsize
  rustc --version
  swiftc --version | head -n 1
} | tee "$OUT_DIR/env.txt"

case "$MODE" in
  list-devices)
    "$APP_BIN" --list-devices | tee "$OUT_DIR/devices.txt"
    ;;
  latency-probe|all)
    echo ""
    echo "==> Running live PF-05 latency probe (if prompted, grant System Audio Recording permission)"
    "$APP_BIN" --latency-probe --kicks "$KICKS" --buffer-frames "$BUFFER_FRAMES" --log "$OUT_DIR/latency-probe.log"
    ;;
  live)
    echo ""
    echo "==> Running live system audio capture for ${DURATION}s (play music in Spotify / Music.app!)"
    "$APP_BIN" --live --duration "$DURATION" --buffer-frames "$BUFFER_FRAMES" --log "$OUT_DIR/live.log"
    ;;
  recovery-watch)
    echo ""
    echo "==> Running RL-02 recovery watcher for ${DURATION}s"
    echo "    Switch your macOS output device (e.g. Speakers <-> AirPods/HDMI) and/or sleep+wake your Mac."
    echo "    Watch stdout & $OUT_DIR/recovery.log for rl02_recovery_complete timings."
    "$APP_BIN" --recovery-watch --duration "$DURATION" --buffer-frames "$BUFFER_FRAMES" --log "$OUT_DIR/recovery.log"
    ;;
esac

echo ""
echo "==> Done. Artifacts written to $OUT_DIR"
