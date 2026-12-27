# Spike S1: Core Audio Process Tap + Rust DSP Pipeline

Throwaway spike code for [issue #6](https://github.com/bentsuuuuu/lyrelight/issues/6) (evaluating PF-05 latency, CPU usage, Beat F-measure, PF-08 real-time safety via `assert_no_alloc`, and RL-02 sleep/output-device recovery).

## Pipeline

```
System Audio (any app)
  -> Core Audio Process Tap (AudioHardwareCreateProcessTap + private Aggregate Device)
  -> Pure-C Real-Time AudioDeviceIOProc (rt_ioproc.c: zero Swift/ObjC/locks/malloc)
  -> Lock-free SPSC float32 PCM C ABI Ring Buffer (Rust, assert_no_alloc guarded)
  -> Rust DSP Core (assert_no_alloc guarded):
       Hann window (1024) -> FFT (2048, rustfft) -> 40-150 Hz bass energy
       -> half-wave rectified log-magnitude spectral flux
       -> causal adaptive threshold (rolling mean + decaying recent-peak floor)
       -> causal 1-hop peak picker + low-latency envelope follower (5 ms attack / 160 ms release)
```

## Preliminary Verdict (macOS 26.6.2 Apple Silicon Cloud VM — Bare-Metal M2 HITL Pending)

| Check | SRS Target | M2 Target (~20% tighter) | Measured (macOS 26.6.2 Cloud VM, `BlackHole 2ch`) | Status |
| --- | --- | --- | --- | --- |
| **PF-05: Audio-to-envelope latency** | `<= 50 ms` (audio-to-light) | `<= 40 ms` (audio-to-light) | **54.08–54.33 ms p50 / 55.78–56.34 ms p95** (128–256 frames) | **NOT MET on VM** (requires bare-metal M2 check — see root cause below) |
| **CPU usage** | Glow budget (PF-02) | -20% | **0.73%–0.87%** total process CPU (`0.082%` pure DSP single-core), **35.2–35.5 MB** RSS | **MET (wide margin)** |
| **Beat F-measure** | Labelled set | — | **0.989** macro F1@±70ms on 8 bass-driven tracks (`0.921` across all 10 incl. 2 stress edges); **20/20 (100%)** live `afplay` & **12/12 (100%)** emitter | **MET on bass-driven; SRS edge gaps documented** |
| **PF-08: RT safety (`assert_no_alloc`)** | Zero alloc / lock / ObjC in IOProc | Zero | **0 violations** (armed in `--release`; self-check caught `2` intentional allocs); pure-C IOProc **0.55–1.52 µs** avg (`<= 24.9 µs` max); **0** dropped frames | **MET** |
| **RL-02: Device switch & sleep recovery** | Auto-recover | Auto-recover | **PASS** on 2/2 live output-device switches (**144–150 ms** rebuild, **160–163 ms** to first live callback, continuous beats); sleep/wake needs bare-metal HITL | **MET (device switch); HITL pending for sleep/wake** |

---

## Verified Results: macOS 26.6.2 Cloud VM (`25G83`)

- **Host / VM**: Cursor Cloud macOS VM (`VirtualMac2,1`, Apple M5 Pro Virtual, 6 CPUs, 10 GiB RAM), macOS 26.6.2 (`25G83`), Xcode 27.2 SDK (`swiftc 6.4.2`, `clang 21.0.0`), `rustc 1.98.1`.
- **Audio Device**: `BlackHole 2ch` (`id=69`, duplex 2-in/2-out, 48 kHz, `outLatency = 0`, `outSafetyOffset = 0`).

### 1. Live PF-05 Loopback Latency Probe (`--latency-probe --kicks 12`, 48 kHz)

| Metric | 128 frames (2.67 ms) | 256 frames (5.33 ms) | 512 frames (10.67 ms) |
| --- | ---: | ---: | ---: |
| `AudioHardwareCreateProcessTap` / `Aggregate` | `OSStatus = 0` | `OSStatus = 0` | `OSStatus = 0` |
| Callbacks (`nonZero`) | `5599` (`648`) | `2797` (`330`) | `1396` (`171`) |
| Frames captured / dropped / rbDropped | `716672` / `0` / `0` | `716032` / `0` / `0` | `714752` / `0` / `0` |
| Pure-C IOProc avg / max (`µs`) | `0.55` / `24.88` | `1.01` / `22.92` | `1.52` / `14.00` |
| Rust DSP hops / avg / max (`µs`) | `2790` / `6.98` / `54.25` | `2787` / `8.50` / `63.71` | `2780` / `9.51` / `41.67` |
| Tap → Envelope handoff p50 / p95 (`ms`) | `1.14` / `2.25` | `1.14` / `2.24` | `1.43` / `2.27` |
| Total Process CPU % (`user` / `sys`) | `0.73%` (`0.053s` / `0.058s`) | `0.83%` (`0.067s` / `0.057s`) | `0.79%` (`0.059s` / `0.060s`) |
| RSS / `assert_no_alloc` violations | `35.4 MB` / `0` | `35.4 MB` / `0` | `35.3 MB` / `0` |
| Kicks Emitted / EnvMatched / BeatMatched | `12` / `12` / `12` | `12` / `12` / `12` | `12` / `12` / `12` |
| `AudioPresent → Envelope >= 0.40` p50 / p95 / max | **54.08 / 55.78 / 55.96 ms** | **54.33 / 56.34 / 56.81 ms** | **59.89 / 65.94 / 66.74 ms** |
| `AudioWrite → Envelope >= 0.40` p50 / p95 | `67.00` / `71.69 ms` | `69.13` / `71.34 ms` | `74.64` / `77.79 ms` |
| `AudioPresent → TapIOProc` p50 / p95 | `53.34` / `54.05 ms` | `53.41` / `54.93 ms` | `58.81` / `63.68 ms` |
| `AudioPresent → BeatTrigger` p50 / p95 | `62.63` / `64.26 ms` | `61.59` / `63.00 ms` | `68.84` / `73.89 ms` |

#### Critical PF-05 Finding: Where the ~54 ms Latency Actually Lives

Our pipeline's own overhead is tiny:
- Pure-C IOProc: **~1 µs**
- Lock-free ring buffer + DSP thread wake + FFT/flux/envelope compute: **~1.1 ms p50** (`~3.9–8.5 µs` pure DSP compute)
- Algorithmic FFT onset crossing (`window = 1024`, `hop = 256`): **~5.3–8.0 ms** (`16.0 ms` peak/beat trigger; drops to `10.67 ms` with `hop = 128`)

**~47–50 ms of the 54 ms on the VM is inside macOS Core Audio's Process Tap HAL delivery itself** (`AudioHardwareCreateProcessTap` aggregate `inSafetyOffset = 1024 frames = 21.33 ms`, invariant across `driftCompensation = true/false`, plus `~20–21.3 ms` `inInputTime - inOutputTime` routing delay on `BlackHole 2ch`, whose own `outLatency = 0` and `outSafetyOffset = 0`).

**Why bare-metal M2 measurement is decisive for PF-05:**
- On real speakers/DAC/HDMI/AirPods, physical `outLatency + outSafetyOffset` shifts the audible sound *later* relative to `inOutputTime`, which narrows the perceived audio-to-light delta — OR if macOS 27's `coreaudiod` still delivers the tap ~47 ms after `inOutputTime` while built-in speakers have only ~5–10 ms DAC latency, then adding a 120 Hz/60 Hz Metal frame (8.3–16.7 ms) would put true audio-to-light at **~45–60 ms** (borderline or slightly over the 40 ms M2-20% / 50 ms SRS budget).
- Run `--latency-probe` on the bare-metal M2 to lock PF-05 in [issue #14](https://github.com/bentsuuuuu/lyrelight/issues/14).

### 2. Live Capture with `afplay` (`--live --duration 10`, 120 BPM Kick WAV, 256 frames)

- `WallDuration = 10.06 s`, `callbacks = 1885 (nonZero = 548)`, `frames = 482560`, `dropped = 0`, `rbDropped = 0`
- `beats = 20 / 20` (exact 4/8/12/16/20 every 2 s), `ioProcAvgUs = 0.95`, `computeAvgUs = 8.21`
- `TapToEnvHandoff`: `p50 = 1.12 ms`, `p95 = 2.23 ms`
- `processCPU = 0.78%`, `rss = 35.2 MB`, `assert_no_alloc_violations = 0 (PASS)`

### 3. RL-02 Output-Device Switch Recovery (`--recovery-watch`, `afplay` 120 BPM)

Switched default output `BlackHole 2ch -> LyrelightRL02TestOutput (Aggregate) -> BlackHole 2ch`:
- Switch `#1`: `ok = true`, `rebuildMs = 150.4 ms` (includes 120 ms HAL settle delay), `firstCbMs = 162.7 ms`, `sr = 48000`
- Switch `#2`: `ok = true`, `rebuildMs = 144.0 ms`, `firstCbMs = 160.3 ms`, `sr = 48000`
- Continuous `20` beats across both switches, `0` dropped frames, `0.87%` CPU, `0` `assert_no_alloc` violations.

### 4. Offline Rust DSP Benchmark & Beat F-Measure (`--offline-bench`, Apple Silicon `rustc 1.98.1`)

- **RT safety (`assert_no_alloc`, PF-08)**: `0` violations across `4,125` hops; negative self-check caught `2` intentional allocations (`ARMED` in `--release`).
- **DSP compute**: `3.92 µs` mean (`3.88 µs` p50, `4.46 µs` p95, `21.08 µs` max) → **0.082% single-core CPU** at 48 kHz.
- **Algorithmic impulse latency**: `8.00 ms` (`envelope >= 0.45`), `16.00 ms` (peak & discrete beat).

| Track | Category | GT | Det | TP | Prec | Rec | F1@±70ms | F1@±50ms | Offset |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `01_edm_4otf_128bpm` | bass-driven | 50 | 60 | 50 | 0.833 | 1.000 | 0.909 | 0.909 | +15.1 ms |
| `02_pop_116bpm` | bass-driven | 45 | 45 | 45 | 1.000 | 1.000 | 1.000 | 1.000 | +15.0 ms |
| `03_house_124bpm_dynamics` | bass-driven | 52 | 52 | 52 | 1.000 | 1.000 | 1.000 | 1.000 | +15.3 ms |
| `04_rock_142bpm` | bass-driven | 50 | 50 | 50 | 1.000 | 1.000 | 1.000 | 1.000 | +15.4 ms |
| `05_hiphop_808_92bpm` | bass-driven | 39 | 39 | 39 | 1.000 | 1.000 | 1.000 | 1.000 | +16.0 ms |
| `06_ballad_76bpm_soft` | bass-driven | 32 | 32 | 32 | 1.000 | 1.000 | 1.000 | 1.000 | +16.5 ms |
| `07_tempo_shift_100_135bpm` | bass-driven | 45 | 45 | 45 | 1.000 | 1.000 | 1.000 | 1.000 | +15.8 ms |
| `08_silence_and_drop_120bpm` | bass-driven | 34 | 34 | 34 | 1.000 | 1.000 | 1.000 | 1.000 | +15.3 ms |
| `09_stress_no_bass_acoustic_110bpm` | srs-stress-edge | 35 | 17 | 17 | 1.000 | 0.486 | 0.654 | 0.654 | +13.0 ms |
| `10_stress_syncopated_bass_108bpm` | srs-stress-edge | 38 | 74 | 36 | 0.486 | 0.947 | 0.643 | 0.643 | +15.1 ms |
| **Macro (bass-driven, n=8)** | | | | | | | **0.989** | **0.989** | |
| **Macro (SRS stress edges, n=2)** | | | | | | | **0.648** | **0.648** | |
| **Macro (all, n=10)** | | | | | | | **0.921** | **0.921** | |

#### FFT Window / Size / Hop Ablation (48 kHz)

| Config (`window / fft / hop`) | DSP CPU (1 core) | Env ≥ 0.45 | Peak / Beat | Bass F1@70 (`n=8`) | Stress F1@70 (`n=2`) |
| --- | ---: | ---: | ---: | ---: | ---: |
| `1024 / 1024 / 256` (5.33 ms hop) | `0.073%` | `8.00 ms` | `16.00 ms` | **1.000** | `0.660` |
| `1024 / 2048 / 256` (default) | `0.082%` | `8.00 ms` | `16.00 ms` | `0.989` | `0.648` |
| `1024 / 2048 / 128` (2.67 ms hop) | `0.172%` | `8.00 ms` | **10.67 ms** | **1.000** | `0.500` |
| `2048 / 2048 / 256` (42.7 ms win) | `0.105%` | `10.67 ms` | `21.33 ms` | **1.000** | `0.200` (`0.000` on acoustic!) |
| `1024 / 2048 / 512` (10.67 ms hop) | `0.058%` | `10.67 ms` | `24.00 ms` | **1.000** | `0.555` |

---

## Points Where the SRS Approach Fails or Needs Care in v1

1. **Core Audio Process Tap HAL Floor (~47–50 ms on `BlackHole 2ch`):** On macOS 26.6.2, `AudioHardwareCreateProcessTap` imposes an aggregate `inSafetyOffset` of `1024` frames (`21.33 ms`) plus ~20 ms HAL tap delay regardless of `bufferFrames` (128 vs 256) or `driftCompensation`. Even with a 0.08% CPU / 8 ms DSP core, end-to-end audio-to-envelope hit `54 ms` on the VM. **Must verify on bare-metal M2 speakers/headphones/HDMI**; if still >40 ms, either relax PF-05 in #14 or evaluate whether `window=1024/hop=128` + immediate-onset envelope brings perceived audio-to-light within budget.
2. **Strict 40–150 Hz Bass-Only Flux Misses Acoustic / Non-Bass Tracks:** On `09_stress_no_bass_acoustic_110bpm`, recall drops to `0.486` (`F1 = 0.654`) at `window=1024` and **`0.000`** at `window=2048` (where tighter bin resolution eliminates mid-frequency bleed). **Recommendation for v1:** keep 40–150 Hz as the primary beat band, with a low-weight secondary mid-band (150–2000 Hz) fallback when bass energy is near silence so acoustic/indie/piano tracks still pulse.
3. **Raw Spectral Flux Is an Onset Detector, Not a Quarter-Note Beat Tracker:** On `10_stress_syncopated_bass_108bpm`, loud off-beat slap bass notes trigger alongside kicks (`P = 0.486, R = 0.947, F1 = 0.643`). For visual edge-glow (`Glow`), pulsing on strong bass onsets actually looks musical, but if v1 expects strict quarter-note beat F-measure on syncopated genres, a lightweight autocorrelation/comb-filter tempo tracker is needed on top of spectral flux.
4. **Adaptive Threshold Needs a Decaying Peak Floor + Strong-Onset Refractory Override:** A naive `multiplier * mean(flux) + offset` + fixed 250 ms refractory gate caused severe phase-inversion on 128 BPM EDM (`F1 = 0.020`) when a weak off-beat bass note fired right after 250 ms and masked the real kick 234 ms later. Adding a decaying recent-peak floor (`0.36 * recent_peak_flux`, 1.4 s decay) + strong-onset override (`>= 1.65x` after 110 ms) raised bass-driven macro F1 from `0.833` to `0.989–1.000`.
5. **Core Audio Aggregate Device Gotchas Discovered on macOS 26.6.2:**
   - **Duplex subdevices shift the tap buffer index:** When the default output is duplex (e.g., `BlackHole 2ch`, USB interfaces, headsets), `inInputData->mBuffers[0]` is the subdevice's own mic/input and the Process Tap lands at `mBuffers[subdeviceInputBufferCount]`. Hardcoding `mBuffers[0]` or assuming `num_buffers > 1` means non-interleaved stereo silently breaks capture.
   - **Nested aggregate devices deadlock `AudioDeviceStart`:** If the user's default output is itself an Aggregate/Multi-Output device, putting it in `kAudioAggregateDeviceSubDeviceListKey` hangs `HAL_HardwarePlugIn_DeviceStart`. Always unwrap via `kAudioAggregateDevicePropertyMainSubDevice` / `kAudioAggregateDevicePropertyActiveSubDeviceList`.
   - **Tap-only aggregates (no clock subdevice) hang `AudioDeviceStart`/`Stop`:** Always attach a real physical/virtual clock subdevice.
   - **Idle silence has 0 IOProc callbacks:** Watchdog recovery must only arm after callbacks have started flowing (`lastWatchdogCallbacks > 0`).
   - **`assert_no_alloc` disables itself in `--release` by default:** Always specify `default-features = false, features = ["warn_debug", "warn_release"]` (or abort in tests) and verify with a negative allocation self-check.

## VM Trust Limits vs Bare-Metal M2 (macOS 27)

1. `BlackHole 2ch` has `outLatency = 0, outSafetyOffset = 0`; bare-metal Speakers/DAC/AirPods/HDMI have real hardware output latency and macOS 27's `coreaudiod` tap safety offset may differ.
2. Virtualized M5 Pro (6 vCPUs) vs bare-metal M2 under real Metal Glow + Lyrics load.
3. VM granted Process Tap without a TCC prompt; bare-metal macOS 27 requires interactive *System Audio Recording* approval (HITL).
4. Sleep/wake (`NSWorkspace.willSleepNotification`/`didWakeNotification`), AirPods HFP `48 kHz <-> 16 kHz` switches, and USB/HDMI hot-unplug require bare-metal HITL.

## Run Locally (HITL on Bare-Metal M2 macOS 27)

```bash
git fetch origin cursor/spike-s1-audio-dsp-9c1c
git checkout cursor/spike-s1-audio-dsp-9c1c
chmod +x spikes/s1-audio-dsp/scripts/run-spike.sh

# 1. Offline Rust tests (assert_no_alloc) + Beat F-measure + DSP microbench
./spikes/s1-audio-dsp/scripts/run-spike.sh --offline-bench

# 2. Optional: evaluate your own labelled WAV + .beats file
./spikes/s1-audio-dsp/scripts/run-spike.sh --offline-bench --wav /path/to/song.wav --beats /path/to/song.beats

# 3. Live PF-05 loopback latency probe (grant System Audio Recording when prompted!)
./spikes/s1-audio-dsp/scripts/run-spike.sh --latency-probe --kicks 12 --buffer-frames 256
./spikes/s1-audio-dsp/scripts/run-spike.sh --latency-probe --kicks 12 --buffer-frames 128

# 4. Live capture while playing Spotify / Music.app
./spikes/s1-audio-dsp/scripts/run-spike.sh --live --duration 20

# 5. RL-02 recovery test: switch output devices (Speakers <-> AirPods/HDMI) & sleep/wake your Mac
./spikes/s1-audio-dsp/scripts/run-spike.sh --recovery-watch --duration 120
```

Artifacts and logs are written to `/tmp/lyrelight-s1-artifacts/`.
