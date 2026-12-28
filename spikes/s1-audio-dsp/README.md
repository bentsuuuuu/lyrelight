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

## Verdict (bare-metal M2, macOS 27.2)

Measured on the reference rig: Mac mini M2 (`Mac14,3`, 8 cores, 16 GB), macOS 27.2 (`26B123`), ad-hoc signed app with System Audio Recording granted.

| Check | SRS target | M2 target (~20% tighter) | Measured on M2 | Status |
| --- | --- | --- | --- | --- |
| **PF-05: audio-to-envelope latency** | `<= 50 ms` audio-to-light | `<= 40 ms` audio-to-light | Envelope `>= 0.40`: **8.04 ms p50 / 9.06 ms p95** (256 frames), **9.14 / 9.98 ms** (128 frames). Discrete beat trigger: **17.1–18.6 ms p50 / 18.1–19.3 ms p95** | **MET** |
| **CPU usage** | Glow budget (PF-02) | -20% | **1.7–2.2%** total process CPU (one core), RSS **34–62 MB** | **MET** |
| **Beat F-measure** | Labelled set | — | Offline: **0.989** macro F1@±70 ms on 8 bass-driven tracks, **0.921** on all 10. Live: **12/12** probe kicks detected | **MET on bass-driven; gaps on stress edges** |
| **PF-08: RT safety (`assert_no_alloc`)** | No alloc / lock / ObjC in the audio callback | Same | **0 violations** in every run; pure-C IOProc **1.25–1.39 µs** avg, **<= 9.9 µs** max; **0** dropped frames | **MET** |
| **RL-02: output-device change** | Auto-recover | Auto-recover | **4/4** switches recovered (Speakers -> External Headphones -> Sound BlasterX Katana 44.1 kHz -> Speakers -> Katana): rebuild **158–287 ms**, first callback **196–458 ms**, DSP retuned to 44.1 kHz automatically | **MET** |
| **RL-02: sleep/wake** | Auto-recover | Auto-recover | **1/1** sleep (~37 s) and wake on Sound BlasterX Katana (USB, 44.1 kHz): tap torn down on `willSleep`, rebuilt on `didWake` in **217 ms**, first callback **1162 ms** after wake; 110 beats afterwards, 0 drops | **MET** |

### M2 measurements (macOS 27.2)

| Metric | `--latency-probe` 256 frames | `--latency-probe` 128 frames | `--live` 20 s (music) | `--recovery-watch` 120 s |
| --- | ---: | ---: | ---: | ---: |
| Output device | Mac mini Speakers | Mac mini Speakers | Mac mini Speakers | 4 switches, 48 / 44.1 kHz |
| `AudioPresent -> TapIOProc` p50 / p95 | 7.85 / 7.88 ms | 9.02 / 9.04 ms | — | — |
| `AudioPresent -> Envelope >= 0.40` p50 / p95 / max | **8.04 / 9.06 / 9.10 ms** | **9.14 / 9.98 / 10.25 ms** | — | — |
| `AudioPresent -> BeatTrigger` p50 / p95 | 18.61 / 19.33 ms | 17.08 / 18.07 ms | — | — |
| Tap -> envelope handoff p50 / p95 | 0.67 / 1.26 ms | 0.67 / 1.25 ms | 0.69 / 1.27 ms | 0.68 / 1.26 ms |
| IOProc avg / max | 1.34 / 9.88 µs | 1.39 / 7.00 µs | 1.25 / 6.12 µs | 1.29 / 8.92 µs |
| DSP compute avg / max per hop | 39.8 / 340 µs | 40.0 / 754 µs | 39.2 / 1101 µs | 38.0 / 16038 µs |
| Process CPU | 2.04% | 2.19% | 1.93% | 1.69% |
| Dropped frames / alloc violations | 0 / 0 | 0 / 0 | 0 / 0 | 0 / 0 |

Notes on the M2 numbers:
- `AudioPresent` is the host time Core Audio scheduled the kick for output. The speaker's own output latency is added after that instant, so the measured figures are an upper bound on audio-to-envelope. Audio-to-light also includes one Metal frame (<= 16.7 ms at 60 Hz) plus display latency, which leaves about 15-25 ms of headroom under the 40 ms M2 budget on the envelope path.
- The ~54 ms seen on the macOS 26.6.2 Cloud VM below is specific to the VM's `BlackHole 2ch` virtual device and its 1024-frame aggregate safety offset. On bare metal, the tap delivers audio ~8-9 ms after the present time.
- DSP compute is ~40 µs per hop on M2, against ~4 µs in the offline benchmark. The timer wraps the whole hop with `Instant`, so it includes cold-cache and core-frequency effects after the DSP thread wakes from its 1 ms sleep, plus any preemption. The 16 ms max in `--recovery-watch` lines up with a device rebuild. At ~40 µs per 5.33 ms hop, this is still ~0.75% of one core. v1 should move the DSP consumer onto a time-constraint thread or drive it from the IOProc wake rather than a sleep loop.
- The first launch waited ~28 s between `s1_launch` and `tap_started` while the System Audio Recording prompt was open. Later launches started in ~70 ms.
- Sleep/wake run (`--recovery-watch`, 121 s): the first callback after wake took 1162 ms, against 196-458 ms for a device switch, most likely because the USB Katana re-enumerates on wake. Right after wake, IOProc max rose to 126 µs and DSP compute max to 50 ms, with 0 drops and 0 alloc violations; process CPU was 0.64%.

---

## Earlier Results: macOS 26.6.2 Cloud VM (`25G83`)

These were measured before the M2 run. The CPU, real-time safety and recovery findings carry over; the PF-05 latency does not, because it comes from the VM's virtual audio device.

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

#### Where the ~54 ms VM Latency Came From (resolved by the M2 run: ~8-9 ms on bare metal)

Our pipeline's own overhead is tiny:
- Pure-C IOProc: **~1 µs**
- Lock-free ring buffer + DSP thread wake + FFT/flux/envelope compute: **~1.1 ms p50** (`~3.9–8.5 µs` pure DSP compute)
- Algorithmic FFT onset crossing (`window = 1024`, `hop = 256`): **~5.3–8.0 ms** (`16.0 ms` peak/beat trigger; drops to `10.67 ms` with `hop = 128`)

**~47–50 ms of the 54 ms on the VM is inside macOS Core Audio's Process Tap HAL delivery itself** (`AudioHardwareCreateProcessTap` aggregate `inSafetyOffset = 1024 frames = 21.33 ms`, invariant across `driftCompensation = true/false`, plus `~20–21.3 ms` `inInputTime - inOutputTime` routing delay on `BlackHole 2ch`, whose own `outLatency = 0` and `outSafetyOffset = 0`).

On the bare-metal M2 with Mac mini Speakers, `AudioPresent -> TapIOProc` was 7.85-9.02 ms, so this floor is an artifact of the VM's virtual device, not of Process Taps in general.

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

1. **PF-05 holds on real hardware, but not on virtual loopback devices:** On the M2, audio-to-envelope is 8-10 ms. On the VM's `BlackHole 2ch`, the Process Tap aggregate added a 1024-frame safety offset and ~20 ms routing delay, giving ~54 ms. Users who route audio through BlackHole/Loopback-style virtual devices may see that higher latency. Measure PF-05 on physical outputs only, and treat virtual devices as a known caveat.
2. **Strict 40–150 Hz Bass-Only Flux Misses Acoustic / Non-Bass Tracks:** On `09_stress_no_bass_acoustic_110bpm`, recall drops to `0.486` (`F1 = 0.654`) at `window=1024` and **`0.000`** at `window=2048` (where tighter bin resolution eliminates mid-frequency bleed). **Recommendation for v1:** keep 40–150 Hz as the primary beat band, with a low-weight secondary mid-band (150–2000 Hz) fallback when bass energy is near silence so acoustic/indie/piano tracks still pulse.
3. **Raw Spectral Flux Is an Onset Detector, Not a Quarter-Note Beat Tracker:** On `10_stress_syncopated_bass_108bpm`, loud off-beat slap bass notes trigger alongside kicks (`P = 0.486, R = 0.947, F1 = 0.643`). For visual edge-glow (`Glow`), pulsing on strong bass onsets actually looks musical, but if v1 expects strict quarter-note beat F-measure on syncopated genres, a lightweight autocorrelation/comb-filter tempo tracker is needed on top of spectral flux.
4. **Adaptive Threshold Needs a Decaying Peak Floor + Strong-Onset Refractory Override:** A naive `multiplier * mean(flux) + offset` + fixed 250 ms refractory gate caused severe phase-inversion on 128 BPM EDM (`F1 = 0.020`) when a weak off-beat bass note fired right after 250 ms and masked the real kick 234 ms later. Adding a decaying recent-peak floor (`0.36 * recent_peak_flux`, 1.4 s decay) + strong-onset override (`>= 1.65x` after 110 ms) raised bass-driven macro F1 from `0.833` to `0.989–1.000`.
5. **Core Audio Aggregate Device Gotchas Discovered on macOS 26.6.2:**
   - **Duplex subdevices shift the tap buffer index:** When the default output is duplex (e.g., `BlackHole 2ch`, USB interfaces, headsets), `inInputData->mBuffers[0]` is the subdevice's own mic/input and the Process Tap lands at `mBuffers[subdeviceInputBufferCount]`. Hardcoding `mBuffers[0]` or assuming `num_buffers > 1` means non-interleaved stereo silently breaks capture.
   - **Nested aggregate devices deadlock `AudioDeviceStart`:** If the user's default output is itself an Aggregate/Multi-Output device, putting it in `kAudioAggregateDeviceSubDeviceListKey` hangs `HAL_HardwarePlugIn_DeviceStart`. Always unwrap via `kAudioAggregateDevicePropertyMainSubDevice` / `kAudioAggregateDevicePropertyActiveSubDeviceList`.
   - **Tap-only aggregates (no clock subdevice) hang `AudioDeviceStart`/`Stop`:** Always attach a real physical/virtual clock subdevice.
   - **Idle silence can stop IOProc callbacks:** The stall watchdog must only fire while the output device is actually running (`kAudioDevicePropertyDeviceIsRunningSomewhere`).
6. **Sample rate changes with the output device:** Switching to the Sound BlasterX Katana moved the aggregate to 44.1 kHz. The DSP must be rebuilt for the new rate on every recovery, as the spike does, or the 40-150 Hz bins and timing drift.
   - **`assert_no_alloc` disables itself in `--release` by default:** Always specify `default-features = false, features = ["warn_debug", "warn_release"]` (or abort in tests) and verify with a negative allocation self-check.

## Still Not Verified

1. **Sleep/wake with built-in speakers or Bluetooth outputs:** only one cycle on the USB Katana was run.
2. **AirPods HFP (`48 kHz <-> 16 kHz`) switches and USB/HDMI hot-unplug.**
3. **CPU under the full load:** the M2 numbers are for the audio pipeline alone, without the Metal Glow (S2) and Lyrics overlay (S3) running.
4. **Beat F-measure on real songs:** the labelled set is synthetic. `--offline-bench --wav song.wav --beats song.beats` accepts real tracks with hand-labelled beats.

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
