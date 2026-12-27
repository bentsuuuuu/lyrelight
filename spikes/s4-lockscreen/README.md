# Spike S4: SkyLight Lock-Screen Window

Throwaway spike code for [issue #9](https://github.com/bentsuuuuu/lyrelight/issues/9) (unblocked by [issue #5](https://github.com/bentsuuuuu/lyrelight/issues/5), adjusted to target macOS 26+ using the Cursor Cloud macOS 26.6.2 VM + bare-metal M2 macOS 27 host).

Tests whether a click-through SwiftUI lyrics overlay (`LSUIElement = true`, `ignoresMouseEvents = true`) delegated to a private SkyLight space (`kSLSSpaceAbsoluteLevelNotificationCenterAtScreenLock = 400`, following the MIT-licensed [Lakr233/SkyLightWindow](https://github.com/Lakr233/SkyLightWindow) pattern) remains visible, keeps animating live, and stays stable on top of the macOS lock screen.

## Verified Results: macOS 26.6.2 Cloud VM (`25G83`)

- **Host / VM**: Grok Build macOS Cloud VM (`VirtualMac2,1`, Apple M4 Pro Virtual, 6 CPUs, 10 GB RAM, 55 GB free SSD), macOS 26.6.2 (`25G83`), SIP enabled, Gatekeeper (`spctl`) enabled, real `loginwindow` + `WindowServer`, Xcode 27.2 SDK (`MacOSX27.2.sdk`).
- **Build & Ad-hoc Signing**: `swiftc` compiled cleanly; `codesign --force --sign -` succeeded; `open` launched with `LSUIElement = true` and zero Gatekeeper blockage.
- **SkyLight Calls (Level 400)**: `dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/Versions/A/SkyLight")` succeeded; `setLevelResult = 0`, `showSpacesResult = 0`, `delegateResult = 0`.
- **Lock-Screen Visibility & Live Animation**: **PASS**
  - Locked via `SACLockScreenImmediate()` (`CGSSessionScreenIsLocked = 1`, `kCGSSessionSecureInputPID = 161`).
  - Overlay remained visible above the live awake lock screen (clock + user password prompt) and above `Window Server`'s black `Display 1 Shield` (`layer=2147483646`) after ~10s of inactivity.
  - Animated live every second while locked (`tick=4 -> 17 -> 35`, indicator switched orange `locked=NO` -> green `locked=YES`, timestamps and cyan word highlights advanced continuously; ~0.6% CPU, ~41 MB RSS, zero crashes).
- **Design Findings**:
  1. **Placement**: Bottom-padded overlays collide with macOS 26's bottom-centered avatar and `Enter Password` prompt; centering the pill vertically keeps both the top clock and bottom password field unobstructed.
  2. **Display Shield**: Level 400 stays visible even over `Display 1 Shield` when the display blanks during idle lock; v1 should decide whether to hide on display sleep when keep-awake (`FR-LK-04`) is off.
- **VM Trust Limits**:
  - Tests macOS 26.6.2, not macOS 15.x.
  - Uses `Apple Paravirtual device` for Metal (`system_profiler SPDisplaysDataType` empty, single 1280x800 virtual display).
  - `CGPreflightScreenCaptureAccess()` is pre-granted inside the VM, so in-guest `screencapture` works directly without TCC prompts.

## Run Locally (HITL on macOS 27 M2)

```bash
chmod +x spikes/s4-lockscreen/scripts/run-spike.sh
./spikes/s4-lockscreen/scripts/run-spike.sh --manual-lock
```

1. Verify the translucent dark lyrics pill appears centered on screen with ticking word highlights and does not intercept clicks.
2. Lock the screen with `Control+Command+Q`.
3. Verify the lyrics pill stays visible above the lock screen, keeps updating its `tick` counter and highlighted words, and leaves both the top clock and bottom password input clear and typeable.
4. Unlock and inspect `/tmp/lyrelight-s4-artifacts/app.log`.

## Run Automated Lock Capture (Disposable macOS VM)

```bash
./spikes/s4-lockscreen/scripts/run-spike.sh --auto-lock
```

Builds and ad-hoc signs `LyrelightS4Spike.app`, captures `01_before_launch.png` and `02_desktop_overlay.png`, locks the screen via `SACLockScreenImmediate()`, captures `03_locked_t03.png`, `03_locked_t10.png`, and `03_locked_t25.png`, and writes `/tmp/lyrelight-s4-artifacts/report.txt`.
