import AppKit
import Darwin
import Foundation
import SwiftUI

// MARK: - Process CPU & RSS Sampler

struct ProcessResourceSnapshot {
    let wallSec: Double
    let userSec: Double
    let sysSec: Double
    let rssMB: Double
}

func sampleProcessResources() -> ProcessResourceSnapshot {
    var ru = rusage()
    getrusage(RUSAGE_SELF, &ru)
    let userSec = Double(ru.ru_utime.tv_sec) + Double(ru.ru_utime.tv_usec) / 1_000_000.0
    let sysSec = Double(ru.ru_stime.tv_sec) + Double(ru.ru_stime.tv_usec) / 1_000_000.0

    var info = mach_task_basic_info()
    var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size) / 4
    let kr = withUnsafeMutablePointer(to: &info) { ptr in
        ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
            task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), intPtr, &count)
        }
    }
    let rssMB = (kr == KERN_SUCCESS) ? Double(info.resident_size) / (1024.0 * 1024.0) : 0.0
    let wallSec = Double(DispatchTime.now().uptimeNanoseconds) / 1_000_000_000.0
    return ProcessResourceSnapshot(wallSec: wallSec, userSec: userSec, sysSec: sysSec, rssMB: rssMB)
}

func cpuPercent(from start: ProcessResourceSnapshot, to end: ProcessResourceSnapshot) -> (total: Double, user: Double, sys: Double) {
    let wall = max(end.wallSec - start.wallSec, 1e-6)
    let u = max(0.0, end.userSec - start.userSec)
    let s = max(0.0, end.sysSec - start.sysSec)
    return ((u + s) / wall * 100.0, u / wall * 100.0, s / wall * 100.0)
}

func percentile(_ sorted: [Double], _ p: Double) -> Double {
    guard !sorted.isEmpty else { return 0.0 }
    let idx = min(sorted.count - 1, max(0, Int((Double(sorted.count - 1) * p).rounded())))
    return sorted[idx]
}

// MARK: - Logger & CLI Config

final class SpikeLogger {
    private let fileHandle: FileHandle?
    private let iso: ISO8601DateFormatter
    private let lock = NSLock()

    init(path: String?) {
        iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let path {
            FileManager.default.createFile(atPath: path, contents: nil)
            fileHandle = FileHandle(forWritingAtPath: path)
            fileHandle?.seekToEndOfFile()
        } else {
            fileHandle = nil
        }
    }

    func log(_ message: String) {
        lock.lock()
        defer { lock.unlock() }
        let line = "[\(iso.string(from: Date()))] \(message)\n"
        if let data = line.data(using: .utf8) {
            FileHandle.standardOutput.write(data)
            fileHandle?.write(data)
            try? fileHandle?.synchronize()
        }
    }
}

enum RunMode: String {
    case bench
    case live
    case demoOverlay = "demo-overlay"
    case probePlayers = "probe-players"
}

struct AppConfig {
    var mode: RunMode = .bench
    var fixturesDir: String = ""
    var cacheDir: String = "/tmp/lyrelight-s3-cache"
    var logPath: String? = nil
    var screenshotPath: String? = nil
    var pollIntervalMs: Int = 500
    var durationSeconds: Double = 10.0
    var skipNetwork: Bool = false
    var hideFromCapture: Bool = false
    var askAutomation: Bool = false
    var targetFps: Int = 0
    var enableGlow: Bool = true

    static func parse(arguments: [String]) -> AppConfig {
        var cfg = AppConfig()
        var i = 1
        while i < arguments.count {
            let arg = arguments[i]
            switch arg {
            case "--bench":
                cfg.mode = .bench
                i += 1
            case "--live":
                cfg.mode = .live
                cfg.askAutomation = true
                i += 1
            case "--demo-overlay":
                cfg.mode = .demoOverlay
                i += 1
            case "--probe-players":
                cfg.mode = .probePlayers
                i += 1
            case "--fixtures" where i + 1 < arguments.count:
                cfg.fixturesDir = arguments[i + 1]
                i += 2
            case "--cache-dir" where i + 1 < arguments.count:
                cfg.cacheDir = arguments[i + 1]
                i += 2
            case "--log" where i + 1 < arguments.count:
                cfg.logPath = arguments[i + 1]
                i += 2
            case "--screenshot" where i + 1 < arguments.count:
                cfg.screenshotPath = arguments[i + 1]
                i += 2
            case "--poll-ms" where i + 1 < arguments.count:
                cfg.pollIntervalMs = max(100, Int(arguments[i + 1]) ?? 500)
                i += 2
            case "--duration" where i + 1 < arguments.count:
                cfg.durationSeconds = max(2.0, Double(arguments[i + 1]) ?? 10.0)
                i += 2
            case "--offline":
                cfg.skipNetwork = true
                i += 1
            case "--hide-from-capture":
                cfg.hideFromCapture = true
                i += 1
            case "--ask-automation":
                cfg.askAutomation = true
                i += 1
            case "--fps" where i + 1 < arguments.count:
                cfg.targetFps = max(0, Int(arguments[i + 1]) ?? 0)
                i += 2
            case "--no-glow":
                cfg.enableGlow = false
                i += 1
            default:
                i += 1
            }
        }
        return cfg
    }
}

// MARK: - Ground-Truth Simulated Player for Automated PF-04 / FR-PB-06 / CPU Bench

final class SimulatedPlayerClock {
    private let lock = NSLock()
    private var anchorPosMs: Double = 4_200.0
    private var anchorMonoNs: UInt64
    private var isPlaying: Bool = true
    private var lastEventMonoNs: UInt64 = 0
    private var lastEventName: String = "start"

    init(startPosMs: Double = 4_200.0) {
        self.anchorPosMs = startPosMs
        self.anchorMonoNs = DispatchTime.now().uptimeNanoseconds
    }

    func truePositionMs(at monoNs: UInt64) -> (posMs: Double, isPlaying: Bool) {
        lock.lock()
        defer { lock.unlock() }
        guard isPlaying else { return (anchorPosMs, false) }
        let elapsedMs = (monoNs >= anchorMonoNs) ? Double(monoNs - anchorMonoNs) / 1_000_000.0 : 0.0
        return (anchorPosMs + elapsedMs, true)
    }

    func seek(to posMs: Double, label: String) -> UInt64 {
        lock.lock()
        defer { lock.unlock() }
        let now = DispatchTime.now().uptimeNanoseconds
        anchorPosMs = posMs
        anchorMonoNs = now
        lastEventMonoNs = now
        lastEventName = label
        return now
    }

    func setPlaying(_ playing: Bool, label: String) -> UInt64 {
        lock.lock()
        defer { lock.unlock() }
        let now = DispatchTime.now().uptimeNanoseconds
        if isPlaying {
            let elapsedMs = (now >= anchorMonoNs) ? Double(now - anchorMonoNs) / 1_000_000.0 : 0.0
            anchorPosMs += elapsedMs
        }
        anchorMonoNs = now
        isPlaying = playing
        lastEventMonoNs = now
        lastEventName = label
        return now
    }
}

func logPlayerProbe(poller: ScriptingBridgePoller, logger: SpikeLogger, askAutomation: Bool) {
    logger.log("=== ScriptingBridge Player Probe (askAutomation=\(askAutomation)) ===")
    for status in poller.probeAll(askUserIfNeeded: askAutomation) {
        let ipc = status.ipcLatencyUs.map { "\($0) us" } ?? "n/a"
        logger.log("player=\(status.player.displayName) bundle=\(status.player.rawValue) running=\(status.isRunning) tcc=\(status.automationDescription) ipc=\(ipc) info=\(status.sampleSummary)")
    }
}

// MARK: - Main App Delegate

final class SpikeS3AppDelegate: NSObject, NSApplicationDelegate {
    private let config: AppConfig
    private let logger: SpikeLogger
    private let poller = ScriptingBridgePoller()
    private let renderMetrics = RenderMetricsCollector()
    private let syncEngine = SyncEngine()
    private var coordinator: LyricsCoordinator?
    private var overlayPanel: LyricsOverlayPanel?
    private var viewModel: OverlayViewModel?
    private var pollTimer: Timer?
    private var lastTrackKey: String?
    /// Live mode touches the poller only from this queue: TCC checks and Apple Events can block for seconds.
    private let pollQueue = DispatchQueue(label: "lyrelight.s3.player-poll", qos: .userInitiated)
    private var livePollInFlight = false
    private var liveTickCount = 0
    private var lastHeartbeatRes: ProcessResourceSnapshot?

    init(config: AppConfig, logger: SpikeLogger) {
        self.config = config
        self.logger = logger
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        logger.log("app_launched mode=\(config.mode.rawValue) pid=\(ProcessInfo.processInfo.processIdentifier) coreVersion=\(coreVersion()) pollMs=\(config.pollIntervalMs) fps=\(config.targetFps) glow=\(config.enableGlow)")

        do {
            coordinator = try LyricsCoordinator(
                localFolder: config.fixturesDir.isEmpty ? nil : config.fixturesDir,
                cacheDir: config.cacheDir
            )
        } catch {
            logger.log("coordinator_init_failed error=\(error)")
            NSApp.terminate(nil)
            return
        }

        switch config.mode {
        case .probePlayers:
            runPlayerProbe(askAutomation: config.askAutomation)
            NSApp.terminate(nil)
        case .bench:
            runFullBenchmark()
        case .demoOverlay:
            runDemoOverlay()
        case .live:
            runLiveMode()
        }
    }

    private func setupOverlayWindow() {
        guard let screen = NSScreen.main ?? NSScreen.screens.first else {
            logger.log("no_screen_available")
            return
        }
        let vm = OverlayViewModel(
            syncEngine: syncEngine,
            renderMetrics: renderMetrics,
            targetFps: config.targetFps,
            enableGlow: config.enableGlow
        )
        let panel = LyricsOverlayPanel(
            screen: screen,
            clickThrough: true,
            hideFromScreenCapture: config.hideFromCapture
        )
        let capsuleFrame = LyricsOverlayPanel.capsuleFrame(for: screen)
        panel.contentViewController = NSHostingController(rootView: LyricsOverlayView(model: vm))
        panel.setFrame(capsuleFrame, display: true)
        panel.orderFrontRegardless()
        viewModel = vm
        overlayPanel = panel
        logger.log("overlay_ready frame=\(NSStringFromRect(panel.frame)) ignoresMouseEvents=\(panel.ignoresMouseEvents) level=\(panel.level.rawValue) sharingType=\(panel.sharingType.rawValue)")
    }

    private func runPlayerProbe(askAutomation: Bool) {
        logPlayerProbe(poller: poller, logger: logger, askAutomation: askAutomation)
    }

    // MARK: - Full Automated Benchmark Suite (UniFFI + PF-06 + PF-04 + FR-PB-06 + Lyrics CPU)

    private func runFullBenchmark() {
        guard let coordinator else {
            NSApp.terminate(nil)
            return
        }

        runPlayerProbe(askAutomation: config.askAutomation)

        logger.log("=== 1. PF-06: End-to-End Swift -> UniFFI -> Rust Lyrics Latency ===")
        try? coordinator.clearAllCaches()

        // Local ELRC/LRC folder lookup
        let localQueries: [TrackQuery] = [
            TrackQuery(artist: "Lyrelight", title: "Neon Edge", album: nil, durationMs: 36_000),
            TrackQuery(artist: "Daft Punk", title: "Get Lucky", album: nil, durationMs: 248_000),
            TrackQuery(artist: "Coldplay", title: "Yellow", album: nil, durationMs: 267_000),
        ]
        var demoDoc: LyricsDocument?
        for q in localQueries {
            let t0 = DispatchTime.now().uptimeNanoseconds
            do {
                let res = try coordinator.fetchFromLocalOnly(query: q)
                let t1 = DispatchTime.now().uptimeNanoseconds
                let swiftMs = Double(t1 - t0) / 1_000_000.0
                let rustMs = Double(res.elapsedUs) / 1000.0
                logger.log(String(format: "PF06_LOCAL track=\"%@ - %@\" swift_e2e_ms=%.3f rust_ms=%.3f ffi_overhead_us=%.1f timing=%@ lines=%d",
                                  q.artist, q.title, swiftMs, rustMs, (swiftMs - rustMs) * 1000.0, "\(res.document.timingKind)", res.document.lines.count))
                if demoDoc == nil {
                    demoDoc = res.document
                }
            } catch {
                logger.log("PF06_LOCAL_ERR track=\"\(q.artist) - \(q.title)\" error=\(error)")
            }
        }

        // Network LRCLIB fetches (cold + warm TLS) & Cache hits (disk + memory)
        let netQueries: [TrackQuery] = [
            TrackQuery(artist: "Coldplay", title: "Yellow", album: nil, durationMs: 267_000),
            TrackQuery(artist: "The Weeknd", title: "Blinding Lights", album: nil, durationMs: 200_000),
            TrackQuery(artist: "Daft Punk", title: "Get Lucky", album: nil, durationMs: 248_000),
            TrackQuery(artist: "Jeff Satur", title: "ลืมไปแล้วว่าลืมยังไง", album: nil, durationMs: 262_000),
            TrackQuery(artist: "Tilly Birds", title: "คิด(แต่ไม่)ถึง", album: nil, durationMs: 274_000),
        ]

        if !config.skipNetwork {
            var netMsList: [Double] = []
            for (idx, q) in netQueries.enumerated() {
                let t0 = DispatchTime.now().uptimeNanoseconds
                do {
                    let res = try coordinator.fetchFromLrclibUncached(query: q)
                    let t1 = DispatchTime.now().uptimeNanoseconds
                    let swiftMs = Double(t1 - t0) / 1_000_000.0
                    let rustMs = Double(res.elapsedUs) / 1000.0
                    netMsList.append(swiftMs)
                    let kind = idx == 0 ? "NET_COLD" : "NET_WARM"
                    logger.log(String(format: "PF06_%@ track=\"%@ - %@\" swift_e2e_ms=%.2f rust_ms=%.2f timing=%@ lines=%d",
                                      kind, q.artist, q.title, swiftMs, rustMs, "\(res.document.timingKind)", res.document.lines.count))
                } catch {
                    logger.log("PF06_NET_ERR track=\"\(q.artist) - \(q.title)\" error=\(error)")
                }
            }
            if !netMsList.isEmpty {
                let sorted = netMsList.sorted()
                logger.log(String(format: "PF06_NET_SUMMARY n=%d cold_ms=%.2f p50_ms=%.2f p95_ms=%.2f max_ms=%.2f",
                                  sorted.count, netMsList[0], percentile(sorted, 0.50), percentile(sorted, 0.95), sorted.last ?? 0))
            }

            // Disk cache (memory cleared before each lookup)
            var diskMsList: [Double] = []
            for _ in 0..<5 {
                for q in netQueries {
                    coordinator.clearMemoryCache()
                    let t0 = DispatchTime.now().uptimeNanoseconds
                    if let _ = try? coordinator.fetchFromCacheOnly(query: q) {
                        let t1 = DispatchTime.now().uptimeNanoseconds
                        diskMsList.append(Double(t1 - t0) / 1_000_000.0)
                    }
                }
            }
            if !diskMsList.isEmpty {
                let sorted = diskMsList.sorted()
                logger.log(String(format: "PF06_DISK_CACHE_SUMMARY n=%d p50_ms=%.3f p95_ms=%.3f max_ms=%.3f",
                                  sorted.count, percentile(sorted, 0.50), percentile(sorted, 0.95), sorted.last ?? 0))
            }

            // Memory cache
            var memMsList: [Double] = []
            for _ in 0..<20 {
                for q in netQueries {
                    let t0 = DispatchTime.now().uptimeNanoseconds
                    if let _ = try? coordinator.fetchFromCacheOnly(query: q) {
                        let t1 = DispatchTime.now().uptimeNanoseconds
                        memMsList.append(Double(t1 - t0) / 1_000_000.0)
                    }
                }
            }
            if !memMsList.isEmpty {
                let sorted = memMsList.sorted()
                logger.log(String(format: "PF06_MEM_CACHE_SUMMARY n=%d p50_ms=%.4f p95_ms=%.4f max_ms=%.4f",
                                  sorted.count, percentile(sorted, 0.50), percentile(sorted, 0.95), sorted.last ?? 0))
            }
        }

        // UniFFI per-frame SyncEngine.queryAt microbenchmark (10,000 calls across Swift <-> Rust FFI)
        guard let doc = demoDoc else {
            logger.log("fatal_no_demo_doc")
            NSApp.terminate(nil)
            return
        }
        syncEngine.loadDocument(document: doc)
        let tBase = DispatchTime.now().uptimeNanoseconds
        _ = syncEngine.updatePlayback(update: PlaybackUpdate(
            positionMs: 4_500.0,
            isPlaying: true,
            observedMonotonicNs: tBase,
            playbackRate: 1.0
        ))

        var ffiUsSamples: [Double] = []
        ffiUsSamples.reserveCapacity(5_000)
        for step in 0..<5_000 {
            let t0 = DispatchTime.now().uptimeNanoseconds
            _ = syncEngine.queryAt(nowMonotonicNs: tBase + UInt64(step) * 5_000_000)
            let t1 = DispatchTime.now().uptimeNanoseconds
            ffiUsSamples.append(Double(t1 - t0) / 1_000.0)
        }
        ffiUsSamples.sort()
        logger.log(String(format: "UNIFFI_QUERY_AT_FFI n=%d p50_us=%.2f p95_us=%.2f p99_us=%.2f max_us=%.2f",
                          ffiUsSamples.count, percentile(ffiUsSamples, 0.50), percentile(ffiUsSamples, 0.95), percentile(ffiUsSamples, 0.99), ffiUsSamples.last ?? 0))

        // ------------------------------------------------------------------
        // 2. Live Click-Through SwiftUI TextRenderer Overlay Bench:
        //    PF-04 (word-sync error p95), FR-PB-06 (seek/pause/resume resync),
        //    TextRenderer.draw latency, and Lyrics-only CPU % & RSS
        // ------------------------------------------------------------------
        logger.log("=== 2. Live SwiftUI TextRenderer Overlay Bench (PF-04, FR-PB-06, Lyrics CPU) ===")
        setupOverlayWindow()
        guard let vm = viewModel else {
            NSApp.terminate(nil)
            return
        }

        vm.trackLabel = "\(doc.artist) — \(doc.title)"
        vm.providerBadge = "local-elrc"
        vm.timingBadge = "WordExact"
        vm.fetchLatencyText = "cached"
        vm.isPlaying = true

        let simClock = SimulatedPlayerClock(startPosMs: 4_200.0) // Starts on Thai ELRC line for visual check!
        let syncErrorsLock = NSLock()
        var steadySyncErrorsMs: [Double] = []
        var resyncPending: (name: String, eventNs: UInt64, targetPosMs: Double, expectPlaying: Bool)? = nil
        var resyncResults: [(name: String, latencyMs: Double, residualErrMs: Double)] = []
        var ignoreSteadySamplesUntilNs: UInt64 = 0

        // Seed initial anchor
        let initNow = DispatchTime.now().uptimeNanoseconds
        let initTrue = simClock.truePositionMs(at: initNow)
        _ = syncEngine.updatePlayback(update: PlaybackUpdate(
            positionMs: initTrue.posMs,
            isPlaying: initTrue.isPlaying,
            observedMonotonicNs: initNow,
            playbackRate: 1.0
        ))

        vm.onTimelineTick = { nowNs, snap in
            let truth = simClock.truePositionMs(at: nowNs)
            let errMs = abs(snap.positionMs - truth.posMs)
            syncErrorsLock.lock()
            if let pending = resyncPending {
                let matchedState = (snap.isPlaying == pending.expectPlaying)
                let matchedPos = abs(snap.positionMs - truth.posMs) < 50.0
                if matchedState && matchedPos {
                    let latencyMs = Double(nowNs - pending.eventNs) / 1_000_000.0
                    resyncResults.append((pending.name, latencyMs, errMs))
                    resyncPending = nil
                }
            } else if nowNs >= ignoreSteadySamplesUntilNs && truth.isPlaying {
                steadySyncErrorsMs.append(errMs)
            }
            syncErrorsLock.unlock()
        }

        // Poll simulated player at `config.pollIntervalMs` (e.g. 500 ms) with realistic +/-6 ms IPC jitter
        var jitterSeed: UInt64 = 0x1234_5678_9ABC_DEF0
        let pollSec = Double(config.pollIntervalMs) / 1000.0
        let startRes = sampleProcessResources()
        renderMetrics.reset()

        pollTimer = Timer.scheduledTimer(withTimeInterval: pollSec, repeats: true) { [weak self] _ in
            guard let self else { return }
            let nowNs = DispatchTime.now().uptimeNanoseconds
            let truth = simClock.truePositionMs(at: nowNs)
            jitterSeed = jitterSeed &* 6364136223846793005 &+ 1442695040888963407
            let u = Double(jitterSeed >> 11) / Double(UInt64(1) << 53)
            let jitterMs = (u * 12.0) - 6.0 // +/-6 ms AppleEvent jitter
            let rep = self.syncEngine.updatePlayback(update: PlaybackUpdate(
                positionMs: max(0.0, truth.posMs + (truth.isPlaying ? jitterMs : 0.0)),
                isPlaying: truth.isPlaying,
                observedMonotonicNs: nowNs,
                playbackRate: 1.0
            ))
            if rep.reason != .none {
                self.logger.log(String(format: "POLL_RESYNC reason=%@ drift_ms=%.2f proc_us=%llu new_pos_ms=%.1f",
                                       "\(rep.reason)", rep.driftMs, rep.processingUs, rep.newPositionMs))
            }
            vm.isPlaying = truth.isPlaying
        }

        // Capture screenshot at t+1.8s (while Thai ELRC line "แสงไฟริมจอกับเนื้อเพลงที่ขยับตรงจังหวะ" is mid-karaoke-fill!)
        if let shotPath = config.screenshotPath {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) { [weak self] in
                let proc = Process()
                proc.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
                proc.arguments = ["-x", shotPath]
                try? proc.run()
                proc.waitUntilExit()
                self?.logger.log("SCREENSHOT_CAPTURED path=\(shotPath) exit=\(proc.terminationStatus)")
            }
        }

        // Schedule FR-PB-06 live resync tests during the active run:
        // t+3.2s: forward seek to 18.8s (English line "Zero lag after seek, pause, or resume")
        // t+5.1s: backward seek to 0.9s (English line "Shining bright along the screen edge")
        // t+6.8s: pause
        // t+8.4s: resume (also measures idle CPU while paused!)
        var pauseStartRes: ProcessResourceSnapshot?
        var pauseEndRes: ProcessResourceSnapshot?

        DispatchQueue.main.asyncAfter(deadline: .now() + 3.2) { [weak self] in
            let evNs = simClock.seek(to: 18_800.0, label: "seek_forward")
            syncErrorsLock.lock()
            resyncPending = ("seek_forward_+11s", evNs, 18_800.0, true)
            ignoreSteadySamplesUntilNs = evNs + UInt64(self?.config.pollIntervalMs ?? 500) * 1_200_000
            syncErrorsLock.unlock()
            self?.logger.log("FR_PB_06_EVENT triggered=seek_forward target_ms=18800")
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 5.1) { [weak self] in
            let evNs = simClock.seek(to: 900.0, label: "seek_backward")
            syncErrorsLock.lock()
            resyncPending = ("seek_backward_-20s", evNs, 900.0, true)
            ignoreSteadySamplesUntilNs = evNs + UInt64(self?.config.pollIntervalMs ?? 500) * 1_200_000
            syncErrorsLock.unlock()
            self?.logger.log("FR_PB_06_EVENT triggered=seek_backward target_ms=900")
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 6.8) { [weak self] in
            let evNs = simClock.setPlaying(false, label: "pause")
            syncErrorsLock.lock()
            resyncPending = ("pause", evNs, simClock.truePositionMs(at: evNs).posMs, false)
            syncErrorsLock.unlock()
            self?.logger.log("FR_PB_06_EVENT triggered=pause")
            // Sample paused idle CPU after pause is observed
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                pauseStartRes = sampleProcessResources()
            }
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 8.6) { [weak self] in
            pauseEndRes = sampleProcessResources()
            let evNs = simClock.setPlaying(true, label: "resume")
            syncErrorsLock.lock()
            resyncPending = ("resume", evNs, simClock.truePositionMs(at: evNs).posMs, true)
            ignoreSteadySamplesUntilNs = evNs + UInt64(self?.config.pollIntervalMs ?? 500) * 1_200_000
            syncErrorsLock.unlock()
            self?.logger.log("FR_PB_06_EVENT triggered=resume")
        }

        // Finish and report all metrics
        let totalDur = max(config.durationSeconds, 10.5)
        DispatchQueue.main.asyncAfter(deadline: .now() + totalDur) { [weak self] in
            guard let self else { return }
            self.pollTimer?.invalidate()
            let endRes = sampleProcessResources()
            let activeCpu = cpuPercent(from: startRes, to: endRes)
            let renderSnap = self.renderMetrics.snapshot()
            let drawSorted = renderSnap.samplesUs.sorted()

            syncErrorsLock.lock()
            let errSorted = steadySyncErrorsMs.sorted()
            let resyncCopy = resyncResults
            syncErrorsLock.unlock()

            self.logger.log(String(format: "PF04_LIVE_OVERLAY_SYNC n=%d p50_ms=%.2f p95_ms=%.2f p99_ms=%.2f max_ms=%.2f poll_ms=%d",
                                   errSorted.count,
                                   percentile(errSorted, 0.50),
                                   percentile(errSorted, 0.95),
                                   percentile(errSorted, 0.99),
                                   errSorted.last ?? 0,
                                   self.config.pollIntervalMs))

            self.logger.log(String(format: "TEXT_RENDERER_DRAW frames=%d fps=%.1f p50_us=%.1f p95_us=%.1f max_us=%.1f",
                                   renderSnap.frames,
                                   Double(renderSnap.frames) / max(endRes.wallSec - startRes.wallSec, 0.1),
                                   percentile(drawSorted, 0.50),
                                   percentile(drawSorted, 0.95),
                                   drawSorted.last ?? 0))

            for item in resyncCopy {
                self.logger.log(String(format: "FR_PB_06_LIVE_RESYNC event=%@ latency_ms=%.1f post_resync_err_ms=%.2f",
                                       item.name, item.latencyMs, item.residualErrMs))
            }

            self.logger.log(String(format: "LYRICS_CPU_ACTIVE wall_s=%.2f total_cpu_pct=%.2f user_pct=%.2f sys_pct=%.2f rss_mb=%.2f fps_cfg=%d glow=%@",
                                   endRes.wallSec - startRes.wallSec, activeCpu.total, activeCpu.user, activeCpu.sys, endRes.rssMB, self.config.targetFps, "\(self.config.enableGlow)"))

            if let pStart = pauseStartRes, let pEnd = pauseEndRes {
                let pausedCpu = cpuPercent(from: pStart, to: pEnd)
                self.logger.log(String(format: "LYRICS_CPU_PAUSED wall_s=%.2f total_cpu_pct=%.2f user_pct=%.2f sys_pct=%.2f",
                                       pEnd.wallSec - pStart.wallSec, pausedCpu.total, pausedCpu.user, pausedCpu.sys))
            }

            NSApp.terminate(nil)
        }
    }

    // MARK: - Demo Overlay Mode (Visual Inspection)

    private func runDemoOverlay() {
        guard let coordinator else {
            NSApp.terminate(nil)
            return
        }
        setupOverlayWindow()
        guard let vm = viewModel else { return }

        let q = TrackQuery(artist: "Lyrelight", title: "Neon Edge", album: nil, durationMs: 36_000)
        guard let res = try? coordinator.fetchFromLocalOnly(query: q) else {
            logger.log("demo_fixture_missing dir=\(config.fixturesDir)")
            NSApp.terminate(nil)
            return
        }

        syncEngine.loadDocument(document: res.document)
        vm.trackLabel = "\(res.document.artist) — \(res.document.title)"
        vm.providerBadge = res.providerName
        vm.timingBadge = "\(res.document.timingKind)"
        vm.fetchLatencyText = String(format: "%.2f ms", Double(res.elapsedUs) / 1000.0)
        vm.isPlaying = true

        let simClock = SimulatedPlayerClock(startPosMs: 500.0)
        let nowNs = DispatchTime.now().uptimeNanoseconds
        _ = syncEngine.updatePlayback(update: PlaybackUpdate(
            positionMs: 500.0,
            isPlaying: true,
            observedMonotonicNs: nowNs,
            playbackRate: 1.0
        ))

        let pollSec = Double(config.pollIntervalMs) / 1000.0
        pollTimer = Timer.scheduledTimer(withTimeInterval: pollSec, repeats: true) { [weak self] _ in
            guard let self else { return }
            let now = DispatchTime.now().uptimeNanoseconds
            let truth = simClock.truePositionMs(at: now)
            let wrapped = truth.posMs.truncatingRemainder(dividingBy: 34_000.0)
            _ = self.syncEngine.updatePlayback(update: PlaybackUpdate(
                positionMs: wrapped,
                isPlaying: true,
                observedMonotonicNs: now,
                playbackRate: 1.0
            ))
        }

        if config.durationSeconds > 0 {
            DispatchQueue.main.asyncAfter(deadline: .now() + config.durationSeconds) { [weak self] in
                self?.pollTimer?.invalidate()
                NSApp.terminate(nil)
            }
        }
    }

    // MARK: - Live HITL Mode (Real Spotify & Music.app via ScriptingBridge)

    private func runLiveMode() {
        guard let coordinator else {
            NSApp.terminate(nil)
            return
        }
        setupOverlayWindow()
        guard let vm = viewModel else { return }

        poller.onPermissionChange = { [weak self] player, status in
            let desc = ScriptingBridgePoller.describeOSStatus(status)
            self?.logger.log("LIVE_AUTOMATION player=\(player.displayName) tcc=\(desc)")
            if status != noErr {
                vm.statusLine = "\(player.displayName): \(desc)"
            }
        }
        poller.onPromptStarted = { [weak self] player in
            self?.logger.log("LIVE_AUTOMATION player=\(player.displayName) tcc=prompting (waiting for user)")
            vm.statusLine = "\(player.displayName): waiting for Automation permission"
        }
        poller.onPermissionCheckTimedOut = { [weak self] player in
            self?.logger.log("LIVE_AUTOMATION player=\(player.displayName) tcc=check_timed_out (AEDeterminePermissionToAutomateTarget blocked > \(ScriptingBridgePoller.permissionCheckTimeout) s; polling directly, the Apple Event triggers consent)")
            vm.statusLine = "\(player.displayName): waiting for Automation permission"
        }

        let livePoller = poller
        let liveLogger = logger
        let askAutomation = config.askAutomation
        let pollMs = config.pollIntervalMs
        pollQueue.async {
            logPlayerProbe(poller: livePoller, logger: liveLogger, askAutomation: false)
            liveLogger.log("live_mode_started poll_ms=\(pollMs) hint=\"Play a track in Spotify or Music.app; seek/pause/resume to observe FR-PB-06 resync\"")
        }

        let startRes = sampleProcessResources()
        let pollSec = Double(config.pollIntervalMs) / 1000.0
        pollTimer = Timer.scheduledTimer(withTimeInterval: pollSec, repeats: true) { [weak self] _ in
            guard let self, !self.livePollInFlight else { return }
            self.livePollInFlight = true
            self.pollQueue.async {
                let sample = livePoller.pollActivePlayer(promptForAutomation: askAutomation)
                DispatchQueue.main.async {
                    self.livePollInFlight = false
                    self.applyLiveSample(sample, vm: vm, coordinator: coordinator, startRes: startRes)
                }
            }
        }
    }

    private func applyLiveSample(_ polled: NowPlayingSample?, vm: OverlayViewModel, coordinator: LyricsCoordinator, startRes: ProcessResourceSnapshot) {
        liveTickCount += 1
        let tickCount = liveTickCount

        guard let sample = polled else {
            if vm.isPlaying || vm.statusLine.isEmpty {
                vm.isPlaying = false
                vm.statusLine = "No active Spotify / Music.app playback detected"
            }
            return
        }

        let rep = self.syncEngine.updatePlayback(update: PlaybackUpdate(
            positionMs: sample.positionMs,
            isPlaying: sample.isPlaying,
            observedMonotonicNs: sample.observedMonotonicNs,
            playbackRate: 1.0
        ))
        vm.isPlaying = sample.isPlaying

        if rep.reason != .none {
            self.logger.log(String(format: "LIVE_RESYNC player=%@ reason=%@ drift_ms=%.1f ipc_us=%llu pos_ipc_us=%llu pos_s=%.2f",
                                   sample.player.displayName, "\(rep.reason)", rep.driftMs, sample.ipcLatencyUs, sample.positionIpcUs, sample.positionMs / 1000.0))
        }

        let trackKey = "\(sample.player.rawValue)|\(sample.trackId)|\(sample.artist)|\(sample.title)"
        if trackKey != self.lastTrackKey {
            self.lastTrackKey = trackKey
            vm.trackLabel = "\(sample.artist) — \(sample.title) (\(sample.player.displayName))"
            vm.providerBadge = "fetching..."
            vm.fetchLatencyText = "—"
            self.syncEngine.clearDocument()
            vm.textCache.invalidate()

            let query = TrackQuery(
                artist: sample.artist,
                title: sample.title,
                album: sample.album,
                durationMs: sample.durationMs
            )
            let t0 = DispatchTime.now().uptimeNanoseconds
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    let res = try coordinator.fetchLyrics(query: query)
                    let t1 = DispatchTime.now().uptimeNanoseconds
                    let e2eMs = Double(t1 - t0) / 1_000_000.0
                    DispatchQueue.main.async {
                        guard self.lastTrackKey == trackKey else { return }
                        self.syncEngine.loadDocument(document: res.document)
                        vm.providerBadge = res.providerName
                        vm.timingBadge = "\(res.document.timingKind)"
                        vm.fetchLatencyText = String(format: "%.1f ms", e2eMs)
                        vm.statusLine = "IPC \(sample.ipcLatencyUs) us · \(res.document.lines.count) lines"
                        self.logger.log(String(format: "LIVE_FETCH_OK track=\"%@ - %@\" provider=%@ cache_hit=%@ timing=%@ e2e_ms=%.2f lines=%d",
                                               sample.artist, sample.title, res.providerName, "\(res.cacheHit)", "\(res.document.timingKind)", e2eMs, res.document.lines.count))
                    }
                } catch {
                    DispatchQueue.main.async {
                        guard self.lastTrackKey == trackKey else { return }
                        vm.providerBadge = "not-found"
                        vm.timingBadge = "—"
                        vm.statusLine = "\(error)"
                        self.logger.log("LIVE_FETCH_ERR track=\"\(sample.artist) - \(sample.title)\" error=\(error)")
                    }
                }
            }
        }

        if tickCount % 20 == 0 {
            let nowRes = sampleProcessResources()
            let cpu = cpuPercent(from: startRes, to: nowRes)
            let windowStart = lastHeartbeatRes ?? startRes
            let windowCpu = cpuPercent(from: windowStart, to: nowRes)
            let windowSec = max(nowRes.wallSec - windowStart.wallSec, 1e-6)
            lastHeartbeatRes = nowRes
            let render = renderMetrics.snapshot()
            renderMetrics.reset()
            let drawP95 = percentile(render.samplesUs.sorted(), 0.95)
            self.logger.log(String(format: "LIVE_CPU_HEARTBEAT wall_s=%.1f cpu_pct=%.2f cpu_pct_window=%.2f fps=%.1f draw_p95_us=%.0f rss_mb=%.1f ipc_us=%llu pos_ipc_us=%llu",
                                   nowRes.wallSec - startRes.wallSec, cpu.total, windowCpu.total, Double(render.frames) / windowSec, drawP95,
                                   nowRes.rssMB, sample.ipcLatencyUs, sample.positionIpcUs))
        }
    }
}

let config = AppConfig.parse(arguments: CommandLine.arguments)
let logger = SpikeLogger(path: config.logPath)
let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let delegate = SpikeS3AppDelegate(config: config, logger: logger)
app.delegate = delegate
app.run()
