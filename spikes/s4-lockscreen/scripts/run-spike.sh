#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SPIKE_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"

MODE="manual"
OUT_DIR="/tmp/lyrelight-s4-artifacts"
SPACE_LEVEL="400"
LOCK_WAIT_POINTS=(3 10 25)
LSUI_ELEMENT="true"

usage() {
  cat << 'EOF'
Usage: run-spike.sh [--auto-lock | --manual-lock] [--out DIR] [--space-level N] [--no-lsui]

  --manual-lock   Build, ad-hoc sign, and run the overlay for human-in-the-loop lock testing (default).
  --auto-lock     Build, launch, capture desktop, invoke SACLockScreenImmediate(), capture at t+3s/10s/25s,
                  and write a report to --out. Intended for disposable VMs.
  --out DIR       Artifact output directory (default: /tmp/lyrelight-s4-artifacts).
  --space-level N SkyLight absolute space level (default: 400).
  --no-lsui       Set LSUIElement=false in Info.plist instead of true.
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --auto-lock) MODE="auto"; shift ;;
    --manual-lock) MODE="manual"; shift ;;
    --out) OUT_DIR="$2"; shift 2 ;;
    --space-level) SPACE_LEVEL="$2"; shift 2 ;;
    --no-lsui) LSUI_ELEMENT="false"; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "Unknown arg: $1" >&2; usage; exit 2 ;;
  esac
done

mkdir -p "$OUT_DIR"
APP_BUNDLE="$OUT_DIR/LyrelightS4Spike.app"
APP_BIN="$APP_BUNDLE/Contents/MacOS/LyrelightS4Spike"
APP_LOG="$OUT_DIR/app.log"
REPORT_FILE="$OUT_DIR/report.txt"

rm -rf "$APP_BUNDLE"
mkdir -p "$APP_BUNDLE/Contents/MacOS"

echo "==> Building LyrelightS4Spike.app (space-level=$SPACE_LEVEL, LSUIElement=$LSUI_ELEMENT)"
swiftc \
  -O \
  -framework AppKit \
  -framework SwiftUI \
  -framework CoreGraphics \
  -framework Foundation \
  "$SPIKE_DIR/Sources/SkyLightOperator.swift" \
  "$SPIKE_DIR/Sources/main.swift" \
  -o "$APP_BIN"

cat > "$APP_BUNDLE/Contents/Info.plist" << EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleExecutable</key>
  <string>LyrelightS4Spike</string>
  <key>CFBundleIdentifier</key>
  <string>com.lyrelight.spike.s4-lockscreen</string>
  <key>CFBundleName</key>
  <string>LyrelightS4Spike</string>
  <key>CFBundlePackageType</key>
  <string>APPL</string>
  <key>CFBundleShortVersionString</key>
  <string>0.1.0</string>
  <key>CFBundleVersion</key>
  <string>1</string>
  <key>LSUIElement</key>
  <${LSUI_ELEMENT}/>
</dict>
</plist>
EOF

echo "==> Ad-hoc signing $APP_BUNDLE"
codesign --force --sign - "$APP_BUNDLE"
codesign -dvv "$APP_BUNDLE" > "$OUT_DIR/codesign.txt" 2>&1

{
  echo "=== Environment ==="
  sw_vers
  sysctl hw.model hw.ncpu hw.memsize
  csrutil status || true
  spctl --status || true
  sysadminctl -screenLock status 2>&1 || true
  swift -e 'import Metal; print("MetalDevice:", MTLCreateSystemDefaultDevice()?.name ?? "nil")' || true
  echo "SpaceLevel: $SPACE_LEVEL"
  echo "LSUIElement: $LSUI_ELEMENT"
} | tee "$REPORT_FILE"

if [[ "$MODE" == "manual" ]]; then
  echo ""
  echo "==> Launching overlay in manual HITL mode."
  echo "    Lock screen with Control+Command+Q, check whether the lyrics banner stays visible and ticking,"
  echo "    verify password typing still works, then unlock and press Ctrl+C here."
  echo "    Log: $APP_LOG"
  LYRELIGHT_S4_LOG="$APP_LOG" LYRELIGHT_S4_LEVEL="$SPACE_LEVEL" "$APP_BIN"
  exit 0
fi

LOCK_HELPER="$OUT_DIR/lock_helper"
cat > "$OUT_DIR/lock_helper.c" << 'EOF'
#include <dlfcn.h>
#include <stdio.h>

typedef void (*SACLockScreenImmediateFn)(void);

int main(void) {
    void *h = dlopen("/System/Library/PrivateFrameworks/login.framework/login", RTLD_NOW);
    if (!h) {
        fprintf(stderr, "dlopen login.framework failed: %s\n", dlerror());
        return 1;
    }
    SACLockScreenImmediateFn fn = (SACLockScreenImmediateFn)dlsym(h, "SACLockScreenImmediate");
    if (!fn) {
        fprintf(stderr, "dlsym SACLockScreenImmediate failed: %s\n", dlerror());
        return 2;
    }
    fn();
    printf("SACLockScreenImmediate invoked\n");
    return 0;
}
EOF
clang "$OUT_DIR/lock_helper.c" -o "$LOCK_HELPER"

SESSION_CHECK="$OUT_DIR/session_check.swift"
cat > "$SESSION_CHECK" << 'EOF'
import CoreGraphics
import Foundation

if let dict = CGSessionCopyCurrentDictionary() as? [String: Any] {
    let locked = dict["CGSSessionScreenIsLocked"] ?? "<absent>"
    let securePID = dict["kCGSSessionSecureInputPID"] ?? "<absent>"
    let onConsole = dict["kCGSSessionOnConsoleKey"] ?? "<absent>"
    print("locked=\(locked) secureInputPID=\(securePID) onConsole=\(onConsole)")
} else {
    print("CGSessionCopyCurrentDictionary=nil")
}
EOF

echo "==> Capturing baseline desktop before launch"
screencapture -x "$OUT_DIR/01_before_launch.png"
echo "BeforeLaunchSession: $(swift "$SESSION_CHECK")" | tee -a "$REPORT_FILE"

echo "==> Launching $APP_BUNDLE via open"
open -n "$APP_BUNDLE" --args --log "$APP_LOG" --space-level "$SPACE_LEVEL" --duration 60
sleep 4

APP_PID="$(pgrep -x LyrelightS4Spike | head -n 1 || true)"
echo "LaunchedPID: ${APP_PID:-NONE}" | tee -a "$REPORT_FILE"
if [[ -z "$APP_PID" ]]; then
  echo "ERROR: LyrelightS4Spike did not stay running" | tee -a "$REPORT_FILE"
  cat "$APP_LOG" 2>/dev/null || true
  exit 1
fi

echo "==> Capturing desktop with overlay"
screencapture -x "$OUT_DIR/02_desktop_overlay.png"
ps -o pid,pcpu,rss,etime,comm -p "$APP_PID" | tee -a "$REPORT_FILE"

echo "==> Locking screen via SACLockScreenImmediate()"
"$LOCK_HELPER" | tee -a "$REPORT_FILE"

ELAPSED=0
for TARGET_SEC in "${LOCK_WAIT_POINTS[@]}"; do
  SLEEP_FOR=$((TARGET_SEC - ELAPSED))
  if (( SLEEP_FOR > 0 )); then
    sleep "$SLEEP_FOR"
    ELAPSED=$TARGET_SEC
  fi
  SHOT="$OUT_DIR/03_locked_t$(printf '%02d' "$TARGET_SEC").png"
  screencapture -x "$SHOT"
  SESSION_STATE="$(swift "$SESSION_CHECK")"
  PS_LINE="$(ps -o pid,pcpu,rss,etime,comm -p "$APP_PID" 2>/dev/null | tail -n 1 || echo "EXITED")"
  echo "Locked_t+${TARGET_SEC}s: session=[$SESSION_STATE] ps=[$PS_LINE] shot=$SHOT size=$(stat -f%z "$SHOT")" | tee -a "$REPORT_FILE"
done

echo "" | tee -a "$REPORT_FILE"
echo "=== Crash Reports ===" | tee -a "$REPORT_FILE"
ls -la "$HOME/Library/Logs/DiagnosticReports"/*LyrelightS4Spike* 2>/dev/null | tee -a "$REPORT_FILE" || echo "none" | tee -a "$REPORT_FILE"

echo "" | tee -a "$REPORT_FILE"
echo "=== App Log ===" | tee -a "$REPORT_FILE"
cat "$APP_LOG" | tee -a "$REPORT_FILE"

echo ""
echo "==> Done. Artifacts in $OUT_DIR"
