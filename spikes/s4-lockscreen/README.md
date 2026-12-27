# Spike S4: SkyLight Lock-Screen Window

Throwaway spike code for [issue #9](https://github.com/bentsuuuuu/lyrelight/issues/9) (unblocked by [issue #5](https://github.com/bentsuuuuu/lyrelight/issues/5)).

Tests whether a click-through SwiftUI lyrics overlay delegated to a private SkyLight space (`kSLSSpaceAbsoluteLevelNotificationCenterAtScreenLock = 400`, following the MIT-licensed [Lakr233/SkyLightWindow](https://github.com/Lakr233/SkyLightWindow) pattern) remains visible, keeps animating live, and stays stable on top of the macOS lock screen.

## Run locally (HITL on macOS 27 M2)

```bash
chmod +x spikes/s4-lockscreen/scripts/run-spike.sh
./spikes/s4-lockscreen/scripts/run-spike.sh --manual-lock
```

1. Verify the translucent dark lyrics pill appears near the bottom of the screen with ticking word highlights and does not intercept clicks.
2. Lock the screen with `Control+Command+Q`.
3. Observe whether the lyrics pill stays visible above the lock screen, keeps updating its `tick` counter and highlighted words, and allows typing your password normally.
4. Unlock and check `/tmp/lyrelight-s4-artifacts/app.log`.

## Run automated lock capture (disposable macOS VM)

```bash
./spikes/s4-lockscreen/scripts/run-spike.sh --auto-lock
```

Builds and ad-hoc signs `LyrelightS4Spike.app`, captures `01_before_launch.png` and `02_desktop_overlay.png`, locks the screen via `SACLockScreenImmediate()`, captures `03_locked_t03.png`, `03_locked_t10.png`, and `03_locked_t25.png`, and writes a full report to `/tmp/lyrelight-s4-artifacts/report.txt`.
