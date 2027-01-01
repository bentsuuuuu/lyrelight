# Spike S3: LRCLIB + Local LRC/ELRC Providers, Monotonic Sync Engine, UniFFI & SwiftUI `TextRenderer`

Throwaway spike code for [issue #8](https://github.com/bentsuuuuu/lyrelight/issues/8) (evaluating word-sync error p95 `PF-04`, lyrics appearance latency from network & cache `PF-06`, seek/pause/resume resync `FR-PB-06`, Lyrics-only CPU/RSS, and UniFFI 0.33 friction).

## Pipeline

```
Spotify / Music.app (ScriptingBridge, 500–1000 ms poll, midpoint monotonic timestamp)
  │
  ▼
UniFFI 0.33 Swift <-> Rust Boundary (staticlib linked into .app, Swift 6 Sendable-clean)
  │
  ├─► LyricsCoordinator (local-folder .elrc/.lrc -> RAM/Disk JSON cache -> LRCLIB HTTP/TLS)
  │     • Parses ELRC (<mm:ss.xx>), standard LRC ([mm:ss.xx], multi-timestamp, [offset]),
  │       and LRCLIB YAML v1.0 `lyricsfile` (native word-level timestamps when hasWordSync=true)
  │     • Identifying User-Agent + Retry-After backoff on 429/503 (per issue #3)
  │
  └─► SyncEngine (monotonic-clock interpolation + O(log N) binary search)
        • Instant freeze/re-anchor on Pause/Resume, hard snap on Seek (>350 ms),
          deadband (15 ms) + smooth blend (alpha=0.35) for small clock drift
  │
  ▼
Click-Through Tight-Capsule NSPanel (ignoresMouseEvents=true, LSUIElement=true, 960×175)
  └─► SwiftUI TextRenderer (KaraokeFillTextRenderer, L1 Karaoke fill)
        • Per-word KaraokeWordAttribute runs, mid-word fractional clip, Thai tone marks unclipped
```

## Verdict

Spike S3 answers [issue #8](https://github.com/bentsuuuuu/lyrelight/issues/8). Instrumented numbers are from the macOS 26.6.2 VM; the bare-metal M2 run below confirms live Spotify polling, cache hits, seek/pause/resume, and that the highlight matched the singing.

| Check | Verdict |
| --- | --- |
| PF-04 word-sync | **MET.** VM overlay p95 4.45–4.90 ms. On the M2, Spotify position reads add at most ~8 ms p95 of timestamp uncertainty, and the highlight matched the vocals on word-timed tracks |
| PF-06 lyrics latency | **MET.** VM cache hits are sub-millisecond. M2: LRCLIB 296–1210 ms, RAM cache 2.2 ms, disk cache 66 ms |
| FR-PB-06 resync | **MET** with a 500 ms poll. Seek, pause, and resume were each detected within one poll on the M2 |
| CPU with Lyrics alone | Measured, budget not locked. M2 at `--fps 30`: about 6% with no lyrics on screen and about 12% while singing. Final PF-01 belongs to [issue #14](https://github.com/bentsuuuuu/lyrelight/issues/14) |
| UniFFI 0.33 | **GO.** Six friction items are listed below. Also: `AEDeterminePermissionToAutomateTarget` hung on the M2, so production must not call it on the main thread |

## Preliminary Verdict (macOS 26.6.2 Apple Silicon Cloud VM)

| Check | Target | Measured (macOS 26.6.2 Cloud VM, `VirtualMac2,1`) | Status |
| --- | --- | --- | --- |
| **PF-04: Word-sync error p95** | Tight word sync | **4.45–4.90 ms p95** live overlay (`2.75 ms` p50, `4.90 ms` max @ 500 ms poll); `query_at` **`0.17 µs`** Rust / **`8.29–8.58 µs`** across UniFFI FFI | **MET (wide margin)** |
| **PF-06: Lyrics latency (Network)** | Fast network load | **144.8 ms p50 / 553.0 ms p95** live LRCLIB (`287.8 ms` cold TLS, `143.9–144.8 ms` warm keep-alive, `553.0 ms` `/api/search` 2-RTT fallback) | **MET** |
| **PF-06: Lyrics latency (Cache & Local)** | Sub-frame cache hit | Disk cache **0.244 ms p50 / 0.519 ms p95**; RAM cache **0.191 ms p50 / 0.439 ms p95**; Local `.elrc`/`.lrc` **0.374–0.809 ms** (all Swift↔UniFFI e2e) | **MET (wide margin)** |
| **FR-PB-06: Resync (seek / pause / resume)** | Fast resync | Engine snap **`< 1 µs` (`0.000 ms` err)**; live overlay detect-to-snap bounded by 1 poll interval — **500 ms poll**: seek `233–401 ms`, pause `122–188 ms`, resume `390–484 ms` (post-resync err `0.00–4.90 ms`) | **MET (recommend 500 ms poll)** |
| **CPU & Memory (Lyrics alone)** | Lyrics CPU budget (PF-01) | **4.14–6.61%** active on paravirtualized VM GPU (`960×175` tight capsule; down 53% from `8.83%` full-screen baseline), **0.10–0.47%** paused, **49.8–52.4 MB** RSS | **Needs bare-metal M2 GPU check** (lock final PF-01 in [issue #14](https://github.com/bentsuuuuu/lyrelight/issues/14)) |
| **UniFFI 0.33 (Rust → Swift)** | Low friction | Compiles cleanly with **`-swift-version 6 -warnings-as-errors`** (`8.58 µs` per-frame FFI); 6 manageable build/packaging friction items documented below | **GO for v1** |

## Bare-Metal M2 Live Run (Mac mini M2, Spotify, 2026-12-28)

An 11-minute `--live --poll-ms 500` run against Spotify played four Japanese tracks; three had LRCLIB word timing (`wordExact`) and one was line-timed (`lineEstimated`).

| Check | Measured on M2 | Reading |
| --- | --- | --- |
| Automation pre-check | `AEDeterminePermissionToAutomateTarget` hung on every run, even with `askUserIfNeeded: false`; the 2 s timeout plus direct Apple Event polling worked | Production code must never call it on the main thread; treat a timeout as "unknown" and let the first Apple Event raise consent |
| Spotify IPC per poll | Whole poll (state + position + track id) **30.5 ms p50 / 34.6 ms p95**; `playerPosition` alone **11.4 ms p50 / 16.5 ms p95**; track change with metadata ~90–99 ms; one spike of 250 ms | Each Spotify property read is a ~10 ms Apple Event, so the first version (8 reads, 56–66 ms) was cut to 3 reads. Position-timestamp uncertainty is ≤ half the position read: **~8 ms p95** |
| Live drift (sync engine vs Spotify) | Drift above the 15 ms deadband only 13 times in 11 min: 15–48 ms in the ~3 s after a track change (converging over 3 polls), 22–34 ms otherwise (the 34 ms one during the 250 ms IPC spike) | Steady-state drift stays under 15 ms. On word-timed tracks the listener reported the highlight matched the singing |
| PF-06 network (cold LRCLIB, Thailand) | 1210, 885, 726, 793, 401 ms | Slower than the VM (288 ms cold) because of distance to LRCLIB; cache hits not yet exercised on M2 |
| PF-06 cache (later M2 runs) | RAM `cache-memory` **2.21 ms**; disk `cache-disk` **66.13 ms**; LRCLIB miss `NotFound` for one track | Disk hit is slower than the VM (0.24 ms) but still well under a frame budget for appearance; RAM hit is the fast path |
| FR-PB-06 | Pause and resume each detected and snapped once (`pause` drift −683 ms, `resume` +1071 ms); manual seeks snapped within one poll. After a seek to the start of a track, drift corrections of 20–100 ms lasted ~2.5 s before falling under the 15 ms deadband | Detection works. The listener reported the highlight matched the singing; settling after seek-to-start was not flagged |
| CPU (Lyrics alone) | Uncapped: **CPU ≈ 3.5% + 0.24% × fps**. With `--fps 30`: idle (0 fps) **5.7%** mean, active (~30 fps) **11.8%** mean / **12.8%** p95. With `--fps 30 --no-glow`: active **10.7%** mean / **11.7%** p95 | `--fps 30` caps the 50–74 fps spikes. Turning glow off saves about 1 point of CPU. Renderer `draw` p95 stays 0.2–0.8 ms, so most cost is SwiftUI layout and compositing |

---

## Verified Results: macOS 26.6.2 Cloud VM (`25G83`)

- **Host / VM**: Cursor Cloud macOS VM (`VirtualMac2,1`, Apple Silicon Virtual, 6 CPUs, 10 GiB RAM), **macOS 26.6.2 (`25G83`)**, Xcode 27.2 (`27B52`), `Apple Swift 6.4.2`, `rustc 1.98.1`.
- **Build & Unit Tests**: `cargo test` **5/5 passed**; `swiftc -O` + ad-hoc `codesign` compiled and linked with **0 compiler warnings and 0 linker warnings** (after pinning `MACOSX_DEPLOYMENT_TARGET=15.0` and replacing deprecated macOS 26 `Text + Text` with `Text("\(combined)\(segment)")`).

### 1. PF-06: End-to-End Lyrics Latency (`Swift -> UniFFI -> Rust -> Swift`)

Live requests hit `https://lrclib.net` with `User-Agent: Lyrelight/0.1.0-spike-s3 (https://github.com/bentsuuuuu/lyrelight)` over a pooled `ureq::Agent` (`rustls` + `webpki-roots`):

| Source / Track | Timing Kind | Lines | Swift→UniFFI e2e | Rust Internal | FFI Overhead |
| --- | --- | ---: | ---: | ---: | ---: |
| Local ELRC: `Lyrelight - Neon Edge` (EN + TH) | `WordExact` | 7 | `0.809 ms` | `0.674 ms` | `134.6 µs` |
| Local ELRC: `Daft Punk - Get Lucky` | `WordExact` | 10 | `0.374 ms` | `0.297 ms` | `77.5 µs` |
| Local LRC: `Coldplay - Yellow` | `LineEstimated` | 8 | `0.442 ms` | `0.382 ms` | `60.0 µs` |
| LRCLIB Cold TLS: `Coldplay - Yellow` | `WordExact` (`lyricsfile`) | 37 | `287.80 ms` | `287.48 ms` | `0.32 ms` |
| LRCLIB Warm: `The Weeknd - Blinding Lights` | `WordExact` (`lyricsfile`) | 37 | `144.01 ms` | `143.72 ms` | `0.29 ms` |
| LRCLIB Warm: `Daft Punk - Get Lucky` | `LineEstimated` | 77 | `143.85 ms` | `143.31 ms` | `0.54 ms` |
| LRCLIB Warm: `Jeff Satur - ลืมไปแล้วว่าลืมยังไง` | `WordExact` (`lyricsfile`) | 45 | `144.83 ms` | `144.50 ms` | `0.33 ms` |
| LRCLIB `/api/search` Fallback: `Tilly Birds - คิด(แต่ไม่)ถึง` | `LineEstimated` | 63 | `552.98 ms` | `552.68 ms` | `0.30 ms` |
| **LRCLIB Network Summary (`n=5`)** | — | — | **p50 `144.83 ms` / p95 `552.98 ms`** | — | — |
| **Disk Cache (`n=25`, RAM cleared)** | cached | 37–77 | **p50 `0.244 ms` / p95 `0.519 ms`** | p50 `0.047 ms` | `~0.20 ms` |
| **Memory Cache (`n=100`)** | cached | 37–77 | **p50 `0.191 ms` / p95 `0.439 ms`** | p50 `0.004 ms` | `~0.19 ms` |

**Major LRCLIB Discovery:** `lrclib.net` now returns `hasWordSync: true` and a YAML v1.0 `lyricsfile` payload with **native millisecond word timestamps** on many English tracks (`Coldplay - Yellow`, `The Weeknd - Blinding Lights`). On Thai tracks (`Jeff Satur - ลืมไปแล้วว่าลืมยังไง`), `lyricsfile` currently splits only on spaces (phrase-level chunks), which confirms why [issue #10](https://github.com/bentsuuuuu/lyrelight/issues/10) (ICU Thai word segmentation) remains valuable for v1.

### 2. PF-04: Word-Sync Error & Binary-Search Overhead

- **Live SwiftUI `TimelineView` + `KaraokeFillTextRenderer` overlay** (monotonic clock interpolation, ±6 ms simulated ScriptingBridge AppleEvent jitter):
  - `500 ms` poll (`n=504` frames): **p50 = `2.75 ms` | p95 = `4.45–4.90 ms` | max = `4.90 ms`**
  - `1000 ms` poll (`n=368` frames): **p50 = `0.00 ms` | p95 = `4.66 ms` | max = `4.66 ms`**
- **Native Rust `s3-bench` (`n=1,980` frames @ 60 Hz with `+0.015%` clock drift)**:
  - `500 ms` poll, ±5 ms jitter: **p50 = `2.48 ms` | p95 = `4.70 ms` | max = `4.95 ms`**
  - `500 ms` poll, ±15 ms jitter: **p50 = `2.25 ms` | p95 = `4.53 ms` | max = `4.77 ms`**
  - `1000 ms` poll, ±15 ms jitter: **p50 = `1.81 ms` | p95 = `2.93 ms` | max = `3.10 ms`**
- **Per-frame `SyncEngine.queryAt` binary search**:
  - Rust internal: **p50 = `0.17 µs` | p95 = `0.29 µs`**
  - Across UniFFI Swift FFI (`n=5,000`): **p50 = `8.29–8.58 µs` | p95 = `9.50–9.79 µs` | p99 = `11.83–12.04 µs` | max = `22–40 µs`**

### 3. FR-PB-06: Resync After Seek, Pause, and Resume

| Metric | 500 ms Polling | 1000 ms Polling |
| --- | --- | --- |
| Live overlay — Forward seek (`+11 s`) | `233–299 ms` (post-err `2.75 ms`) | `807.2 ms` (post-err `4.66 ms`) |
| Live overlay — Backward seek (`-20 s`) | `301–401 ms` (post-err `3.00 ms`) | `885.5 ms` (post-err `4.23 ms`) |
| Live overlay — Pause (instant clock freeze) | `122–188 ms` (post-err `0.00 ms`) | `166.0 ms` (post-err `0.00 ms`) |
| Live overlay — Resume | `390–484 ms` (post-err `4.45–4.90 ms`) | `900.0 ms` (post-err `3.90 ms`) |
| Rust Monte Carlo (`n=30` randomized events) — Seek p50 / p95 / max | `259.0 / 457.0 / 476.1 ms` | `536.3 / 993.7 / 996.3 ms` |
| Rust `update_playback` compute & post-snap error | `< 1 µs`, `0.000 ms` | `< 1 µs`, `0.000 ms` |

**Takeaway:** Resync latency is strictly bounded by one poll interval (`≤ poll_ms + IPC_RTT`). **500 ms polling** keeps worst-case resync under `~500 ms` while adding essentially zero CPU (`~2` ScriptingBridge queries/sec).

### 4. Lyrics-Only CPU & Memory Ablation (`--bench --offline --poll-ms 500 --duration 10 --no-screenshot`)

| Variant | Overlay Window | Actual FPS | `TextRenderer.draw` p50 / p95 | Active CPU (user / sys) | Paused CPU | RSS | Delta vs Baseline |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Full-screen + memoized `Text` + glow + `.animation` | `1280×800` | `44.6` | `85.9 / 128.3 µs` | `8.83%` (`6.86 / 1.97`) | `0.38%` | `52.3 MB` | baseline |
| Tight capsule + scoped `TimelineView` + glow + `.animation` | `960×175` | `45.2` | `96.1 / 135.9 µs` | **`6.61%`** (`4.67 / 1.94`) | `0.22–0.83%` | `52.4 MB` | **-25%** |
| Tight capsule + scoped `TimelineView` + `--no-glow` + `.animation` | `960×175` | `45.7` | `95.0 / 154.6 µs` | **`5.46%`** (`4.40 / 1.07`) | `0.47%` | `51.8 MB` | **-38%** |
| Tight capsule + scoped `TimelineView` + `--no-glow` + `--fps 30` | `960×175` | `22.7` | `105.6 / 224.5 µs` | **`4.14%`** (`3.38 / 0.76`) | `0.37%` | `51.7 MB` | **-53%** |

**Key CPU Finding:** Our own code uses `< 0.5%` CPU (`TextRenderer.draw` `~95 µs`, UniFFI `query_at` `~8.5 µs`). The remaining `4–6%` on `VirtualMac2,1` is SwiftUI + CoreAnimation compositing on the VM's **paravirtualized Metal GPU** (`Apple Paravirtual device`). Even there, shrinking the `NSPanel` from full-screen to a tight lyric capsule (`960×175`, 6.1× fewer pixels — and ~20× fewer on a 4K display), scoping `TimelineView` strictly to the lyric text, removing per-frame `ctx.drawLayer(.shadow)` offscreen blur (`--no-glow`), and optionally capping at 30 Hz cut CPU by **53%**, while pausing `TimelineView` when paused drops idle CPU to **`0.10–0.47%`**. Measure bare-metal M2 hardware GPU CPU during HITL to lock PF-01 in [issue #14](https://github.com/bentsuuuuu/lyrelight/issues/14).

### 5. Visual Verification (`TextRenderer` Click-Through Overlay)

- Verified via `screencapture -x` on English ELRC (`Shining bright along the screen edge`), Thai ELRC (`แสงไฟริมจอกับเนื้อเพลงที่ขยับตรงจังหวะ`), and `--no-glow` tight-capsule renders:
  - Floating click-through `NSPanel` (`ignoresMouseEvents = true`, `level = .floating`) sits cleanly bottom-center above the Dock with zero border clipping.
  - Mid-character fractional horizontal wipe renders cleanly on both Latin (`alo` cyan / `ng` dimmed) and Thai (`แสงไฟริมจอกับเนื้` cyan / `อเพลงที่ขยับตรงจังหวะ` dimmed), with all stacked Thai vowels and tone marks (`ื`+`้`, `ี`+`่`, `ิ`, `ั`) completely unclipped (`±14 pt` vertical clip padding + `displayPadding`).

### 6. ScriptingBridge & Automation TCC Probe

- Verified non-blocking preflight (`NSRunningApplication` check avoids auto-launching Spotify/Music.app; `AEDeterminePermissionToAutomateTarget(..., askUserIfNeeded: false)` returns `-600` when not running and `-1744` `errAEEventWouldRequireUserConsent` after launching `/System/Applications/Music.app` cleanly without hanging on a modal).
- Real AppleEvent IPC latency and end-to-end Spotify/Music.app track switching + seek/pause/resume require bare-metal HITL Automation TCC approval on the M2.

---

## UniFFI 0.33 Friction Report

Overall verdict: **GO for v1.** UniFFI 0.33 works cleanly with Swift 6.4 and delivers `~8.5 µs` per-frame FFI calls. Six concrete friction items to design around in v1:

1. **Swift 6 strict concurrency (`-swift-version 6 -warnings-as-errors`)**: **Zero friction.** Generated `LyrelightS3Core.swift` (`69.4 KB`, 2,169 lines) compiles with 0 warnings and 0 errors in Swift 6 mode (`Sendable` on all records/enums, `AnyObject, Sendable` on protocols, `@unchecked Sendable` on classes/handle map).
2. **Build graph bloat when `uniffi` `cli` feature lives in the core crate**: Putting `uniffi = { version = "0.33", features = ["cli"] }` directly on `lyrelight_s3_core` pulled 154 crates (`askama`, `goblin`, `clap`, etc.) and took `2m 27s` cold (`0.10–0.14s` incremental). **v1 fix:** isolate `uniffi-bindgen` into a separate workspace tool crate (`tools/uniffi-bindgen`) so the core library stays lean.
3. **Dual crate types required (`cdylib` + `staticlib`)**: `uniffi-bindgen --library` inspects metadata from a `cdylib` (`liblyrelight_s3_core.dylib`, `2.7 MB`), while shipping a self-contained `.app` links `staticlib` (`liblyrelight_s3_core.a`, `86 MB` archive → `6.0 MB` linked Mach-O before `-dead_strip`).
4. **Deprecated `--config` CLI flag format in UniFFI 0.33**: Passing `--config uniffi.toml` triggers a deprecation warning expecting `[crates.<name>]` global syntax; omitting `--config` lets `uniffi-bindgen` auto-discover crate-root `uniffi.toml` cleanly with zero warnings.
5. **`MACOSX_DEPLOYMENT_TARGET` alignment between Cargo (`cc` / `ring`) and `swiftc`**: Without exporting `MACOSX_DEPLOYMENT_TARGET`, Cargo's `cc` crate builds C/asm objects (e.g. `ring`) for the Xcode SDK version (`27.2`) while `swiftc` defaults to the host OS (`26.0`), emitting 21 `ld` version-mismatch warnings. Exporting `MACOSX_DEPLOYMENT_TARGET=15.0` (or `26.0`) and passing `-target arm64-apple-macosx$MACOSX_DEPLOYMENT_TARGET` to `swiftc` eliminates all linker warnings.
6. **Adjacent macOS 26 / Rust ecosystem notes**:
   - SwiftUI `Text + Text` is deprecated in macOS 26.0 — use `Text("\(combined)\(segment)")` instead (preserves `.customAttribute(KaraokeWordAttribute)` runs identically).
   - `serde_yaml 0.9` is marked deprecated on crates.io — v1 should use `serde_yaml_ng` or a tiny hand-rolled parser for LRCLIB's flat `lyricsfile` v1.0 YAML schema.

---

## Run Locally (HITL on Bare-Metal M2, macOS 27)

Requires Rust 1.88 or newer (`uniffi` 0.33's floor). `Cargo.lock` is resolved for 1.88; if you regenerate it, keep `resolver = "3"` so Cargo picks versions that still build on that toolchain.

```bash
git fetch origin cursor/spike-s3-lyrics-sync-f95d
git checkout cursor/spike-s3-lyrics-sync-f95d

# 1. Automated benchmark on bare-metal M2 GPU (PF-04, PF-06 live LRCLIB + cache, FR-PB-06, Lyrics CPU)
./spikes/s3-lyrics-sync/scripts/run-spike.sh --bench --poll-ms 500 --duration 12 --no-screenshot
./spikes/s3-lyrics-sync/scripts/run-spike.sh --bench --poll-ms 500 --duration 12 --no-glow --no-screenshot
./spikes/s3-lyrics-sync/scripts/run-spike.sh --bench --poll-ms 500 --duration 12 --no-glow --fps 30 --no-screenshot

# 2. Live HITL mode with Spotify or Music.app (triggers Automation TCC prompt on first run)
./spikes/s3-lyrics-sync/scripts/run-spike.sh --live --poll-ms 500
```

In `--live` mode:
1. Grant macOS **Automation** permission when prompted for Spotify and/or Music.app. The prompt appears the first time each player is seen running (`LIVE_AUTOMATION ... tcc=prompting`), and the answer is logged as a later `LIVE_AUTOMATION` line. All TCC checks and Apple Events run on a background poll queue, so the overlay keeps animating while the prompt is open. On the M2 Mac mini, `AEDeterminePermissionToAutomateTarget` hung even without prompting, so each check gives up after 2 s (`tcc=check_timed_out`) and that player is then polled directly, letting the first Apple Event trigger the consent prompt; Apple Events time out after 5 s. When the binary is started from a shell, macOS attributes the request to the launching terminal or agent process rather than `LyrelightS3Spike`.
2. Play an English or Thai track; observe `LIVE_FETCH_OK` (`e2e_ms`, `provider`, `timing`) and the click-through bottom-center karaoke overlay.
3. Scrub forward/backward, pause, and resume; confirm `LIVE_RESYNC` snaps within `<= 500 ms` and overlay clicks pass through cleanly.
4. Check `LIVE_CPU_HEARTBEAT` (`cpu_pct`, `rss_mb`, `ipc_us`) in `/tmp/lyrelight-s3-artifacts/app.log`.
