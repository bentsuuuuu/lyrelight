# Spike S2: Metal Edge-Glow Overlay (G1 Pulse & G8 Aurora)

Throwaway spike code for [issue #7](https://github.com/bentsuuuuu/lyrelight/issues/7) (extended by [issue #12](https://github.com/bentsuuuuu/lyrelight/issues/12) to benchmark both **G1 Pulse** and **G8 Aurora**).

## What This Spike Builds

- **Per-display borderless, click-through `NSPanel`** (`LSUIElement = true` / `.accessory` activation policy, `.nonactivatingPanel`, `hidesOnDeactivate = false`, `ignoresMouseEvents = true`, `level = .screenSaver`, `collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]`, auto-rebuilt on `NSApplication.didChangeScreenParametersNotification`).
- **Direct `CAMetalLayer` + per-display `CADisplayLink` renderer** (`maximumDrawableCount = 3`, `presentsWithTransaction = false`, zero per-frame heap allocations via `setVertexBytes`/`setFragmentBytes`, precompiled `GlowShaders.metallib` with runtime `.metal` fallback).
- **Two Metal shaders** driven by a deterministic fake audio envelope (independent of S1):
  - **G1 Pulse** (v1 default): SDF rounded rectangle + smooth interior corner distance (`distSoft`, zero 45° miter creases) + multi-layer exponential glow falloff (+ static Reduce Motion variant for NFR-AX-01).
  - **G8 Aurora** (heaviest v1 shader): 3-octave domain-warped 3D Ashima/Gustavson simplex noise field flowing seamlessly along all four edges, driven by loudness.
- **Border-frame geometry optimization** (`--geometry border-frame` vs `--geometry fullscreen`): 4 non-overlapping edge quads (24 vertices, no vertex buffer) covering the perimeter + notch so Apple Silicon TBDR skips fragment shading on interior screen tiles while producing pixel-identical output.
- **Mocked notch safe area** (`--notch mock` default, plus `--notch real` using `NSScreen.safeAreaInsets` / `auxiliaryTopLeftArea` / `auxiliaryTopRightArea`): smooth polynomial SDF union wrapping the glow seamlessly around a top-center notch cutout.
- **Zero-callback silent idle (PF-03)**: when audio goes silent, presents one transparent clear frame and calls `CADisplayLink.invalidate()` so zero frame callbacks and zero Metal command buffers execute.
- **Screen-sharing exclusion (FR-LD-08)**: sets `NSPanel.sharingType = .none` by default, verified automatically against both `ScreenCaptureKit` (`SCScreenshotManager`) and `screencapture` CLI.

---

## Bare-Metal M2 Results (macOS 27.2 `26B123`, two external displays)

- **Host**: Mac mini `Mac14,3` (Apple M2, 8 CPUs), macOS 27.2 (`26B123`). Shaders compiled at runtime from `GlowShaders.metal` (Command Line Tools only, no `xcrun metal`).
- **Displays**: `3440x1440@1x` (max 100 Hz) + `2560x1440@1x` (max 75 Hz), about 8.6 Mpx in total. Neither has a notch, so the notch is mocked.
- **CPU %** is process CPU time divided by wall time, so it is a share of **one core** (7.4% of one core is about 0.9% of the 8-core machine).

| Phase (both displays) | CPU % `1.0×` | GPU p50 / p95 `1.0×` (ms) | CPU % `0.5×` | GPU p50 / p95 `0.5×` (ms) |
| --- | ---: | ---: | ---: | ---: |
| **G1 Pulse** (`border-frame`) | **7.45%** | `0.48` / `2.11` | `6.85%` | `0.14` / `1.28` |
| **G8 Aurora** (`border-frame`) | **7.35%** | `1.97` / `3.58` | `6.85%` | `0.53` / `2.15` |
| G1 Pulse (`fullscreen`) | `6.81%` | `0.74` / `2.60` | `6.66%` | `0.20` / `1.70` |
| G8 Aurora (`fullscreen`) | `7.02%` | `2.21` / `3.93` | `5.14%` | `0.59` / `2.58` |
| **Silent Idle (PF-03)** | **0.0056%**, `0` callbacks, `0` command buffers | — | `0.0066%`, `0` callbacks | — |

- **FR-LD-08**: PASS. `ScreenCaptureKit` edge diff `46.79 -> 0.03`, `screencapture` `46.82 -> 0.09`, shareable `CGWindowList` windows `2 -> 0`.
- **Fullscreen & Spaces**: PASS (`edgeLuma = 112.4`, non-activating, click-through, still visible after leaving fullscreen).
- **HITL visual judgment**: the owner judged both G1 Pulse and G8 Aurora as looking good on both displays (2026-12-28).
- **CPU encode** p50 is `0.08–0.11 ms`. p95 is `0.2–4.6 ms` and one G8 `0.5×` frame hit `66 ms`. These spikes come from `nextDrawable()` waits on the main thread, not from encode work.
- **Frame rate**: with `--fps 60`, `CADisplayLink` cannot hit 60 Hz exactly on 100 Hz and 75 Hz panels. The total of 125 frames/s fits 50 Hz + 75 Hz (shown as `62.5 FPS/disp`). Frame-interval stats are pooled across both displays, so use the GPU and encode times as frame time.

### Verdict against the SRS

| Requirement | Budget | M2 measured (two displays) | Status |
| --- | --- | --- | --- |
| **NFR-PF-02** Glow alone, G1 Pulse | ≤ 3% CPU on M1, about **2.4%** on M2 (map rig rule: about 20% tighter) | **7.45%** (`6.85%` at `0.5×`) | **NOT MET** |
| **NFR-PF-02** Glow alone, G8 Aurora | same | **7.35%** (`6.85%` at `0.5×`) | **NOT MET** |
| **NFR-PF-03** no music playing | ≤ 0.5% CPU, no frame callback | **0.0056%**, `0` callbacks | **MET** |
| **FR-LD-08** hidden in screen sharing | `sharingType = .none` | edge diff `0.03` / `0.09` | **MET** |
| Fullscreen apps and Spaces | stays above, click-through | `edgeLuma = 112.4` | **MET** |
| Visual quality | HITL | owner: both look good | **MET** |

Even split per display (about 3.7% each), one display would still be over both the 3% M1 figure and the 2.4% M2 budget.

### What the M2 numbers say

1. **CPU does not depend on the shader.** G1 and G8 both cost about 7.4% of a core, and `0.5×` scale saves only about 0.5 points. CPU cost comes from the per-frame display-link and submission work across two displays. Lowering the frame rate or the number of display links is what reduces CPU, not cheaper shaders.
2. **G8 is about 4× heavier than G1 on the GPU** (`1.97` vs `0.48 ms` p50), but its worst p95 of `3.9 ms` still fits inside a 10 ms frame at 100 Hz. At `0.5×`, G8 drops to about G1's native cost.
3. **PF-03 holds on real hardware**: no callbacks or command buffers run during silence.

## Ticket #24: CPU levers for NFR-PF-02

[#24](https://github.com/bentsuuuuu/lyrelight/issues/24) asks whether Glow can get under the 2.4% M2 budget. The spike now has four levers:

| Flag | What it changes |
| --- | --- |
| `--driver display-link` | One `CADisplayLink` per display on the main thread (the S2 baseline). |
| `--driver metal-link` | One `CAMetalDisplayLink` per display on a dedicated render thread. |
| `--driver shared-timer` | One `DispatchSourceTimer` for every display on a background queue, not locked to vsync. |
| `--fps N` | Frame rate requested from the driver. |
| `--lean` | Reuses the render pass descriptor and adds a GPU completion handler on every 8th frame only (each handler wakes a Metal callback thread). |
| `--skip-epsilon E` | Skips a frame when beat and loudness both moved less than `E` since the last rendered frame, for at most 0.25 s. |
| `--max-displays N` | Panels on the first `N` displays only. |

The interactive menu has the same options under **Frame Driver**, so you can judge whether 30 Hz still looks smooth.

Run the whole matrix (7 variants × G1/G8 × all displays/one display, then PF-03 per driver, about 5 minutes at 8 s per phase):

```bash
./spikes/s2-metal-glow/scripts/run-spike.sh --pf02-matrix --phase-seconds 8 --out /tmp/lyrelight-pf02-m2
cat /tmp/lyrelight-pf02-m2/pf02-matrix.txt
```

### VM results (macOS 26.6.2 Cloud VM, 2 × `1280x800@1x` at 60 Hz, one simulated)

Two displays, CPU as a share of one core, budget 2.4%:

| Variant | G1 | G8 | FPS/disp |
| --- | ---: | ---: | ---: |
| S2 baseline: display-link 60 Hz | 4.41% | 5.16% | 60 |
| display-link 60 Hz lean | 4.74% | 4.99% | 60 |
| metal-link 60 Hz lean | 4.78% | 4.87% | 60 |
| display-link 30 Hz lean | 2.39% | 2.40% | 30 |
| metal-link 30 Hz lean | 2.28% | 2.55% | 30 |
| **shared-timer 30 Hz lean** | **2.12%** | **2.27%** | 30 |
| **metal-link 30 Hz lean skip** | **2.19%** | **2.32%** | 27.6 |

PF-03 still passes with every driver detecting silence itself (0 callbacks, 0 command buffers, 0.005–0.02% CPU).

What the VM says:

1. **Frame rate is the lever that matters.** Halving it roughly halves CPU. Lean encode and moving off the main thread change little at 60 Hz.
2. At 30 Hz, the shared timer is the cheapest driver: one wakeup per frame for all displays instead of one per display.
3. The VM numbers are not the verdict. Its GPU is paravirtual and its displays are 60 Hz, while the M2 has 100 Hz and 75 Hz panels and about 4× the pixels. The M2 matrix decides #24.

### Bare-metal M2 matrix (2027-01-01, macOS 27.2 `26B123`)

Same Mac mini and two displays as the S2 run above. 8 s per phase, 2.4% budget, CPU as a share of one core.

| Variant (two displays) | G1 | G8 | FPS/disp |
| --- | ---: | ---: | ---: |
| S2 baseline: display-link 60 Hz | 14.21% | 14.37% | 62.5 |
| display-link 60 Hz lean | 11.78% | 14.05% | 58–62 |
| metal-link 60 Hz lean | 13.52% | 10.84% | 62.5 |
| display-link 30 Hz lean | 7.70% | 7.63% | 29.2 |
| metal-link 30 Hz lean | 6.12% | 7.01% | 29.2 |
| shared-timer 30 Hz lean | 5.74% | 5.66% | 30.0 |
| **metal-link 30 Hz lean skip** | **5.07%** | **5.19%** | 26.6 |

One display (the 3440×1440 panel): the S2 baseline is 6.67% / 6.61% at 50 FPS/disp (`CADisplayLink` at a requested 60 Hz lands on 50 Hz of a 100 Hz panel). The cheapest one-display row is metal-link 30 Hz lean skip at 3.22% / 3.12%.

PF-03 still passes with every driver detecting silence itself (0 callbacks, 0 command buffers, 0.017–0.031% CPU).

**Verdict: no variant keeps both G1 and G8 within 2.4% on two displays, or on one display.** Frame rate still helps: 30 Hz roughly halves CPU versus 60 Hz, and skipping unchanged frames is the cheapest 30 Hz row. Moving off the main thread and lean encode do not close the gap.

**The 2026-12-28 S2 CPU numbers did not reproduce.** The same S2 code and flags, re-run on 2027-01-01, measured **10.36%** (G1) and **9.34%** (G8) for border-frame, against 7.45% / 7.35% four days earlier. GPU p50 matched the first run (G1 0.48 ms, G8 1.98 ms). The #24 matrix baseline on the same day was about 14.2%, and its G1 GPU p50 was 1.22 ms, so that matrix sat above even the same-day S2 re-run. CPU on this Mac moves by several points between sessions. The lever ranking inside the matrix still stands: 30 Hz is roughly half of 60 Hz, and the cheapest two-display row is still about 5.1%, more than double the 2.4% budget.

The re-run's FR-LD-08 and fullscreen checks failed only because screen-capture permission was declined (`could not create image from display`, edge luma 0). Those checks had already passed on 2026-12-28. Silent idle still passed (0.018%, 0 callbacks).

`CAMetalDisplayLink` produced frames on the M2 (metal-link rows are not 0 FPS), so the VM shadow stall did not show up in this matrix. Whether the shadow workaround is what kept it alive was not checked separately.

**HITL:** the owner judged 30 Hz smooth enough on both displays for G1 and G8 (2027-01-01).

### Decision (2027-01-01)

The owner chose to keep Glow at 60 Hz and raise the budget instead of dropping the frame rate. New NFR-PF-02: Glow alone **≤ 16% of one core on the M2 rig**, which is about **≤ 20% on M1** under the map's rule that the M2 budget is about 20% tighter. The highest two-display 60 Hz row in the matrix was 14.37%. Under this ceiling the 60 Hz baseline meets PF-02. The SRS file is not in this repo, so the owner still has to paste the new target into the SRS. NFR-PF-01 (Glow + Lyrics ≤ 5% on M1) is now tighter than Glow alone and needs its own decision.

### Known quirks

- **`CAMetalDisplayLink` stalls on a shadowless panel (VM).** When the link starts after the panel is on screen and `hasShadow = false`, the window server never presents its first 2–4 drawables and the link stops calling back. `startRendering` turns the shadow on for one run-loop turn as a workaround. Check on the M2 whether it is still needed.
- **The benchmark starts from a run-loop `Timer`**, not a main-queue block. Otherwise the runner's nested `RunLoop.main.run(until:)` never drains the main queue, and drivers that report silence with `DispatchQueue.main.async` never stop.

## Preliminary Verdict (macOS 26.6.2 Apple Silicon Cloud VM)

| Check | Requirement | Measured (macOS 26.6.2 Cloud VM, 60 Hz) | Status |
| --- | --- | --- | --- |
| **G1 Pulse CPU & Frame Time** | PF-02 (v1 default) | **2.93%** CPU (1 disp) / **4.62%** CPU (2 sim disp), **0.85 ms** GPU p50 (`1.03 ms` p95), **0.18 ms** CPU encode p50, **37.1 MB** RSS, locked **60.0 FPS** | **Under 3% on one VM display only; M2 dual-display NOT MET (see above)** |
| **G8 Aurora CPU & Frame Time** | PF-02 (heaviest shader, #12) | **3.88%** CPU (1 disp) / **4.84%** CPU (2 sim disp), **1.52 ms** GPU p50 (`1.61 ms` p95), **0.10 ms** CPU encode p50 (`1.11 ms` GPU p95 at `--render-scale 0.5`), **37.2 MB** RSS, locked **60.0 FPS** | **Over 3% even on the VM; M2 dual-display NOT MET (see above)** |
| **Silent Idle CPU** | PF-03 (no frame callback) | **0.006%–0.01%** CPU (`0.0003s` user / `0.0003s` sys over 10 s), **`0` callbacks**, **`0` command buffers**, `CADisplayLink` invalidated | **PASS** |
| **Fullscreen Apps & Spaces** | Above fullscreen + Spaces | **PASS** — panel stayed visible (`isVisible=Y`, `isOnActiveSpace=Y`) above native fullscreen Space and after returning to Desktop, non-activating (`NSApp.isActive=N`), click-through (`ignoresMouseEvents=Y`), edge luma `73.5` over `~23` dark fullscreen app | **PASS** |
| **Hidden During Screen Sharing** | FR-LD-08 (`sharingType = .none`) | **PASS** — `ScreenCaptureKit` & `screencapture` edge diff dropped from `42.65` (`.readOnly` control) to **`0.03`** (`.none` protected); `CGWindowList` shareable count `1 -> 0` | **PASS** |
| **Mocked Notch & Visual Quality** | HITL judgment | Verified via screenshots on macOS 26.6.2 VM (smooth bezel + notch fillets, clean G1 halo & translucent G8 aurora curtains); owner approved both shaders on M2 + both external displays (2026-12-28) | **PASS** |

---

## Verified Results: macOS 26.6.2 Cloud VM (`25G83`)

- **Host / VM**: Cursor Cloud macOS VM (`VirtualMac2,1`, 6 CPUs, 10 GiB RAM), **macOS 26.6.2 (`25G83`)**, Xcode 27.2 SDK (`MacOSX27.2.sdk`), `Apple Swift 6.4.2`, precompiled `GlowShaders.metallib`.
- **Metal GPU**: `Apple Paravirtual device` (`unifiedMemory = true`).
- **Display**: 1 × `Apple Virtual` (`1280x800 pt @1x`, `maxFPS = 60`, `safeAreaInsets = 0`). Simulated 2-display runs (`--simulate-displays 2`) create 2 independent `NSPanel` + `CAMetalLayer` + `CADisplayLink` pipelines.

### 1. Single Display (`1280x800@1x`, 60 Hz, 10 s per phase, scale `1.0`)

| Phase | Process CPU % | User / Sys (s) | RSS (MB) | FPS/disp | Callbacks | CPU Encode p50 / p95 / max (ms) | GPU Exec p50 / p95 / max (ms) |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| **G1 Pulse** (`border-frame`) | **2.93%** | `0.137` / `0.156` | `69.8`* | `60.0` | `600` | `0.180` / `0.285` / `0.389` | `0.847` / `1.026` / `1.196` |
| **G8 Aurora** (`border-frame`) | **3.88%** | `0.189` / `0.198` | `69.8`* | `60.0` | `600` | `0.100` / `0.136` / `0.175` | `1.520` / `1.611` / `3.107` |
| **G1 Pulse** (`fullscreen`, 6 s) | `4.12%` | `0.123` / `0.124` | `69.8`* | `60.0` | `360` | `0.275` / `0.342` / `0.566` | `1.011` / `1.081` / `6.128` |
| **G8 Aurora** (`fullscreen`, 6 s) | `3.87%` | `0.117` / `0.115` | `69.8`* | `60.0` | `360` | `0.098` / `0.129` / `0.242` | `1.548` / `1.626` / `1.782` |
| **Silent Idle (PF-03)** | **0.006%** | `0.0003` / `0.0003` | `69.7`* | `0.0` | **`0`** | `0.000` / `0.000` / `0.000` | `0.000` / `0.000` / `0.000` |

*\*Includes ~32 MB of `ScreenCaptureKit` framework buffers mapped during the in-process FR-LD-08 verification phase; pure Metal runs below sit at **37.0–37.2 MB RSS**.*

### 2. Simulated Two Displays (`2 × 1280x800@1x`, 60 Hz, 10 s per phase)

#### Native scale (`--render-scale 1.0`)

| Phase | Process CPU % | RSS (MB) | FPS/disp | Callbacks | CPU Encode* p50 / p95 (ms) | GPU Exec p50 / p95 (ms) |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| **G1 Pulse** (`border-frame`) | **4.62%** | `37.1` | `60.0` | `1200` | `12.139`* / `17.615`* | `0.834` / `1.063` |
| **G8 Aurora** (`border-frame`) | **4.84%** | `37.2` | `59.9` | `1200` | `0.076` / `17.373`* | `0.816` / `1.590` |
| **G1 Pulse** (`fullscreen`, 6 s) | `4.71%` | `37.2` | `60.0` | `720` | `0.075` / `0.112` | `0.854` / `1.045` |
| **G8 Aurora** (`fullscreen`, 6 s) | `4.47%` | `37.2` | `60.0` | `720` | `0.059` / `0.100` | `1.296` / `1.515` |
| **Silent Idle (PF-03)** | **0.01%** | `36.9` | `0.0` | **`0`** | `0.000` / `0.000` | `0.000` / `0.000` |

#### Half-resolution drawable scale (`--render-scale 0.5`, bilinearly upscaled by WindowServer)

| Phase | Process CPU % | RSS (MB) | FPS/disp | CPU Encode* p50 / p95 (ms) | GPU Exec p50 / p95 (ms) |
| --- | ---: | ---: | ---: | ---: | ---: |
| **G1 Pulse** (`border-frame`) | **4.38%** | `37.0` | `60.0` | `0.074` / `0.116` | `0.829` / `0.963` |
| **G8 Aurora** (`border-frame`) | **4.86%** | `37.1` | `60.0` | `0.076` / `0.260` | `0.891` / **`1.108`** (-30% vs 1.0×) |
| **G1 Pulse** (`fullscreen`, 6 s) | `4.40%` | `37.1` | `59.9` | `0.076` / `0.262` | `0.842` / `0.951` |
| **G8 Aurora** (`fullscreen`, 6 s) | `4.65%` | `37.2` | `59.9` | `0.073` / `16.412`* | **`0.595`** (-54%) / `1.124` |
| **Silent Idle (PF-03)** | **0.01%** | `36.9` | `0.0` | `0.000` / `0.000` | `0.000` / `0.000` |

*\*`cpuEncodeMs` brackets `metalLayer.nextDrawable()`. When `--simulate-displays 2` runs two panels on the same 60 Hz virtual display, vsync phase alignment can occasionally fill a panel's 3-drawable pool so `nextDrawable()` blocks 12–19 ms waiting for WindowServer's vsync release, while actual CPU encode work stays `~0.06–0.18 ms`. On real separate displays each panel owns its own display vsync; v1 should still encode on a dedicated render queue or guard `nextDrawable()` so main-thread UI never stalls.*

#### `--fps 120` run (2 simulated displays, 8 s)

The VM's `Apple Virtual` display caps at `maxFPS = 60`, so `CADisplayLink` locked at `59.5–60.0 FPS/disp` (`3.50%` CPU for G1 Pulse, `4.09%` CPU for G8 Aurora, `0.01%` Silent Idle with `0` callbacks). True 120 Hz ProMotion requires bare-metal testing.

### 3. FR-LD-08 Screen Sharing & Fullscreen/Spaces Verification

- **ScreenCaptureKit (`SCScreenshotManager.captureImage`)**: **PASS** — `.readOnly` control edge diff = `42.65`, `.none` protected edge diff = **`0.03`**. Note: `SCShareableContent` still lists the panel in `content.windows` metadata (`ownWindows = 1`), while `SCScreenshotManager` completely excludes its pixels from the captured frame.
- **`screencapture` CLI**: **PASS** — `.readOnly` control edge diff = `42.65`, `.none` protected edge diff = **`0.03`**; `CGWindowListCopyWindowInfo` shareable window count (`kCGWindowSharingState != 0`) dropped from `1` to `0`.
- **Native Fullscreen App & Spaces**: **PASS** — launched a separate regular Cocoa app (`LyrelightS2FullscreenTarget.app`), entered a native macOS Fullscreen Space, verified `isVisible = true`, `isOnActiveSpace = true`, `NSApp.isActive = false`, `isKeyWindow = false`, `ignoresMouseEvents = true`, verified bright glow over the dark fullscreen Space (`edgeLuma = 73.5` vs `~23` background), and verified panels remained visible on active Space after exiting fullscreen back to Desktop.

---

## Design Findings Carried Into v1

1. **Triple-buffered `CAMetalLayer` (`maximumDrawableCount = 3`)**: Double buffering (`2`) caused 16.6 ms `nextDrawable()` stalls even on a single display; raising to `3` brought single-display encode p50 down to `0.10–0.18 ms`.
2. **Smooth interior corner distance (`distSoft`)**: Standard rounded-box SDF produces visible 45° diagonal miter creases inside wide ambient blooms against dark fullscreen windows. Combining bezel SDF (`distEdge`) for the crisp inner rim with a smoothly blended interior corner distance (`distSoft`) and wide tail fade removes both corner creases and inner box edges.
3. **`--render-scale 0.5` is a high-leverage safety valve for G8 Aurora on 4K/5K Retina displays**: Soft ambient edge glow has no high-frequency sub-pixel detail; rendering at 0.5× backing scale cut G8 Aurora GPU p95 by ~30% even at `1280x800@1x` and scales quadratically (4× fewer fragments) on 2× Retina external displays without visible softness loss.
4. **Xcode 27.2 / macOS 26+ SDK**: Use `CGWindowLevelKey.statusWindow` (not `.statusBarWindow`) and synchronous `NSLock.withLock` wrappers for Swift 6 concurrency cleanliness.

## VM Trust Limits vs Bare-Metal M2 (macOS 27 + Two External Displays)

1. **Pixel count**: VM is `1280x800@1x` (1.02 Mpx per panel) vs two real external displays on M2 (e.g., 2× 4K/Retina = 8–16+ Mpx total). Expect higher GPU load on M2, making the `border-frame` geometry and `--render-scale 0.5` benchmarks important to compare locally.
2. **Paravirtualized GPU**: `Apple Paravirtual device` timings do not reflect bare-metal M2 GPU clocks, memory bandwidth, or WindowServer compositor cost across two physical scanout engines.
3. **60 Hz virtual cap & no physical notch**: 120 Hz ProMotion and real `NSScreen.safeAreaInsets` need bare-metal hardware.
4. **HITL visual judgment**: A human must judge how G1 Pulse and G8 Aurora look across both external displays (and test real Zoom/Meet/Discord/OBS screen sharing).

---

## Run Locally (HITL on Bare-Metal M2 with Both External Displays)

```bash
git fetch origin cursor/spike-s2-metal-glow-a1f2
git checkout cursor/spike-s2-metal-glow-a1f2
chmod +x spikes/s2-metal-glow/scripts/run-spike.sh

# 1. Interactive HITL mode (use the "✦ S2" menu bar item to judge G1 Pulse, G8 Aurora,
#    G1 Static / Reduce Motion, mocked notch, silent idle, and FR-LD-08 screen sharing)
./spikes/s2-metal-glow/scripts/run-spike.sh --interactive

# 2. Automated benchmark across ALL attached displays at native 1.0x scale (60 Hz)
./spikes/s2-metal-glow/scripts/run-spike.sh --benchmark --fps 60 --phase-seconds 10 --out /tmp/lyrelight-s2-m2-scale10

# 3. Optional: compare 0.5x render scale on Retina/4K displays (especially for G8 Aurora)
./spikes/s2-metal-glow/scripts/run-spike.sh --benchmark --fps 60 --phase-seconds 10 --render-scale 0.5 --no-screen-share-check --no-fullscreen-check --out /tmp/lyrelight-s2-m2-scale05
```

Check during HITL:
1. Open `/tmp/lyrelight-s2-m2-scale10/report.txt` for **PF-02** (G1 Pulse & G8 Aurora CPU % and frame time), **PF-03** (Silent Idle CPU % and `0` callbacks), **FR-LD-08** (`PASS`), and **Fullscreen & Spaces** (`PASS`).
2. In `--interactive` mode, switch between **G1 Pulse**, **G8 Aurora**, and **G1 Static**, swipe across Spaces / enter a fullscreen app (e.g., YouTube/Safari/VS Code), verify clicks pass through cleanly, and verify the glow disappears in a real screen-sharing preview (Zoom / Discord / QuickTime Screen Recording).
