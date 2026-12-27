# Spike S2: Metal Edge-Glow Overlay (G1 Pulse & G8 Aurora)

Throwaway spike code for [issue #7](https://github.com/bentsuuuuu/lyrelight/issues/7) (extended by [issue #12](https://github.com/bentsuuuuu/lyrelight/issues/12) to measure both **G1 Pulse** and **G8 Aurora**).

Tests:
- One borderless, click-through `NSPanel` per display (`LSUIElement = true` / `.accessory` activation policy, floating over native macOS fullscreen apps and across Spaces).
- Two Metal edge-glow shaders driven by a deterministic fake envelope (independent of S1):
  - **G1 Pulse** (default): SDF rounded rectangle + multi-layer glow falloff (+ static Reduce Motion variant).
  - **G8 Aurora** (heaviest v1 shader): 3-octave domain-warped 3D simplex noise field along the edge, driven by loudness.
- Mocked notch safe area (smooth SDF union around a top-center notch cutout + optional real `NSScreen.safeAreaInsets` detection).
- **PF-02**: CPU with Glow alone, per shader.
- **PF-03**: Idle CPU when silent, with zero frame callbacks running (`CADisplayLink` invalidated after presenting one transparent clear frame).
- **Frame time**: CPU encode time + Metal GPU execution time (`MTLCommandBuffer.gpuStartTime`/`gpuEndTime`).
- **FR-LD-08**: Hidden during screen sharing (`NSPanel.sharingType = .none`), verified against `ScreenCaptureKit` and `screencapture`.

## Run Locally (HITL on Bare-Metal M2 with Both External Displays)

```bash
chmod +x spikes/s2-metal-glow/scripts/run-spike.sh

# 1. Interactive HITL mode (use the "✦ S2" menu bar icon to judge G1 Pulse, G8 Aurora, mocked notch, silent idle, FR-LD-08)
./spikes/s2-metal-glow/scripts/run-spike.sh --interactive

# 2. Automated benchmark across all attached displays (PF-02 G1 & G8, PF-03 silent idle, FR-LD-08, fullscreen & Spaces)
./spikes/s2-metal-glow/scripts/run-spike.sh --benchmark --fps 60 --phase-seconds 10
```

Artifacts (`report.txt`, `metrics.json`, `app.log`, and PNG screenshots) are written to `/tmp/lyrelight-s2-artifacts/`.
