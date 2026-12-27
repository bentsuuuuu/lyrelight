import AppKit
import Darwin
import Foundation
import Metal
import QuartzCore

struct PercentileStats: Codable {
    let count: Int
    let mean: Double
    let p50: Double
    let p95: Double
    let p99: Double
    let max: Double

    static func compute(_ samples: [Double]) -> PercentileStats {
        guard !samples.isEmpty else {
            return PercentileStats(count: 0, mean: 0, p50: 0, p95: 0, p99: 0, max: 0)
        }
        let sorted = samples.sorted()
        let sum = sorted.reduce(0.0, +)
        func pct(_ p: Double) -> Double {
            let idx = min(sorted.count - 1, Int((Double(sorted.count - 1) * p).rounded()))
            return sorted[idx]
        }
        return PercentileStats(
            count: sorted.count,
            mean: sum / Double(sorted.count),
            p50: pct(0.50),
            p95: pct(0.95),
            p99: pct(0.99),
            max: sorted.last ?? 0
        )
    }
}

struct PhaseResult: Codable {
    let name: String
    let style: String
    let geometry: String
    let renderScale: Double
    let displayCount: Int
    let targetFPS: Int
    let durationSeconds: Double
    let processCpuPercent: Double
    let userCpuSeconds: Double
    let sysCpuSeconds: Double
    let rssMB: Double
    let callbacksFired: Int
    let commandBuffersSubmitted: Int
    let drawableTimeouts: Int
    let effectiveFPSPerDisplay: Double
    let cpuEncodeMs: PercentileStats
    let gpuExecMs: PercentileStats
    let frameIntervalMs: PercentileStats
}

struct DisplayInfo: Codable {
    let index: Int
    let widthPt: Double
    let heightPt: Double
    let backingScale: Double
    let pixelWidth: Int
    let pixelHeight: Int
    let maxFPS: Int
    let safeAreaTopPt: Double
    let isSimulated: Bool
}

struct FullscreenCheckResult: Codable {
    let enteredFullscreen: Bool
    let panelsVisibleOverFullscreen: Bool
    let panelsOnActiveSpaceOverFullscreen: Bool
    let appRemainedNonActivating: Bool
    let panelsClickThrough: Bool
    let edgeMeanBrightnessOverDarkFullscreen: Double
    let panelsVisibleAfterReturningToDesktop: Bool
    let passed: Bool
    let note: String
}

struct BenchmarkReport: Codable {
    let timestamp: String
    let macOSVersion: String
    let hardwareModel: String
    let cpuCount: Int
    let metalDeviceName: String
    let hasUnifiedMemory: Bool
    let displays: [DisplayInfo]
    let phases: [PhaseResult]
    let screenShareResults: [CaptureDiffResult]
    let fullscreenResult: FullscreenCheckResult?
}

struct ProcessUsageSnapshot {
    let wallTime: CFTimeInterval
    let userCpuSec: Double
    let sysCpuSec: Double
    let rssMB: Double

    static func capture() -> ProcessUsageSnapshot {
        var ru = rusage()
        getrusage(RUSAGE_SELF, &ru)
        let userSec = Double(ru.ru_utime.tv_sec) + Double(ru.ru_utime.tv_usec) / 1_000_000.0
        let sysSec = Double(ru.ru_stime.tv_sec) + Double(ru.ru_stime.tv_usec) / 1_000_000.0

        var info = mach_task_basic_info()
        var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size / MemoryLayout<natural_t>.size)
        let kerr = withUnsafeMutablePointer(to: &info) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
                task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), intPtr, &count)
            }
        }
        let rssBytes = (kerr == KERN_SUCCESS) ? Double(info.resident_size) : 0.0
        return ProcessUsageSnapshot(
            wallTime: CACurrentMediaTime(),
            userCpuSec: userSec,
            sysCpuSec: sysSec,
            rssMB: rssBytes / (1024.0 * 1024.0)
        )
    }
}

final class BenchmarkRunner {
    private let config: SpikeConfig
    private let metalContext: SharedMetalContext
    private let envelopeGenerator: FakeEnvelopeGenerator
    private let panelManager: OverlayPanelManager
    private let logger: SpikeLogger

    init(
        config: SpikeConfig,
        metalContext: SharedMetalContext,
        envelopeGenerator: FakeEnvelopeGenerator,
        panelManager: OverlayPanelManager,
        logger: SpikeLogger
    ) {
        self.config = config
        self.metalContext = metalContext
        self.envelopeGenerator = envelopeGenerator
        self.panelManager = panelManager
        self.logger = logger
    }

    func runAll() {
        let outDir = URL(fileURLWithPath: config.artifactsDir)
        try? FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)

        var phases: [PhaseResult] = []
        var screenShareResults: [CaptureDiffResult] = []
        var fullscreenResult: FullscreenCheckResult? = nil

        if config.verifyScreenShare {
            logger.log("=== Phase: FR-LD-08 Screen Share Exclusion ===")
            let verifier = ScreenShareVerifier(logger: logger)
            screenShareResults = verifier.verify(panelManager: panelManager, artifactsDir: outDir)
        }

        // Capture visual screenshots of G1 Pulse and G8 Aurora with mocked notch if requested.
        if config.captureScreenshots {
            captureVisualScreenshots(outDir: outDir)
        }

        if config.verifyFullscreen {
            logger.log("=== Phase: Fullscreen App & Spaces Behavior ===")
            fullscreenResult = runFullscreenCheck(outDir: outDir)
        }

        // Ensure FR-LD-08 default (hidden from screen sharing) is active during performance benchmarks.
        panelManager.setHideFromScreenShare(config.hideFromScreenShare)

        // Phase 1: G1 Pulse (default border-frame)
        phases.append(runPhase(
            name: "G1 Pulse (border-frame)",
            style: .g1Pulse,
            palette: .lyrelight,
            geometry: .borderFrame,
            renderScale: config.renderScale,
            envelope: .loud,
            duration: config.phaseSeconds
        ))

        // Phase 2: G8 Aurora (border-frame)
        phases.append(runPhase(
            name: "G8 Aurora (border-frame)",
            style: .g8Aurora,
            palette: .aurora,
            geometry: .borderFrame,
            renderScale: config.renderScale,
            envelope: .loud,
            duration: config.phaseSeconds
        ))

        // Phase 3: G1 Pulse (fullscreen triangle comparison)
        phases.append(runPhase(
            name: "G1 Pulse (fullscreen)",
            style: .g1Pulse,
            palette: .lyrelight,
            geometry: .fullscreen,
            renderScale: config.renderScale,
            envelope: .loud,
            duration: min(config.phaseSeconds, 6.0)
        ))

        // Phase 4: G8 Aurora (fullscreen triangle comparison)
        phases.append(runPhase(
            name: "G8 Aurora (fullscreen)",
            style: .g8Aurora,
            palette: .aurora,
            geometry: .fullscreen,
            renderScale: config.renderScale,
            envelope: .loud,
            duration: min(config.phaseSeconds, 6.0)
        ))

        // Phase 5: Silent Idle (PF-03 — zero frame callbacks)
        phases.append(runSilentIdlePhase(duration: config.phaseSeconds))

        let report = BenchmarkReport(
            timestamp: ISO8601DateFormatter().string(from: Date()),
            macOSVersion: ProcessInfo.processInfo.operatingSystemVersionString,
            hardwareModel: sysctlString("hw.model") ?? "unknown",
            cpuCount: ProcessInfo.processInfo.processorCount,
            metalDeviceName: metalContext.device.name,
            hasUnifiedMemory: metalContext.device.hasUnifiedMemory,
            displays: collectDisplayInfos(),
            phases: phases,
            screenShareResults: screenShareResults,
            fullscreenResult: fullscreenResult
        )

        writeReport(report, to: outDir)
    }

    private func runFullscreenCheck(outDir: URL) -> FullscreenCheckResult {
        let targetApp = outDir.appendingPathComponent("LyrelightS2FullscreenTarget.app")
        guard FileManager.default.fileExists(atPath: targetApp.path) else {
            return FullscreenCheckResult(
                enteredFullscreen: false,
                panelsVisibleOverFullscreen: false,
                panelsOnActiveSpaceOverFullscreen: false,
                appRemainedNonActivating: false,
                panelsClickThrough: false,
                edgeMeanBrightnessOverDarkFullscreen: 0,
                panelsVisibleAfterReturningToDesktop: false,
                passed: false,
                note: "Missing helper app at \(targetApp.path)"
            )
        }

        let markerURL = outDir.appendingPathComponent("fullscreen_ready.marker")
        try? FileManager.default.removeItem(at: markerURL)

        let origHidden = panelManager.isHiddenFromScreenShare
        panelManager.setHideFromScreenShare(false)
        panelManager.updateSettings { s in
            s.style = .g1Pulse
            s.palette = .lyrelight
            s.notchMode = config.notchMode
            s.showNotchPill = true
            s.intensity = 1.2
        }
        envelopeGenerator.mode = .loud
        panelManager.startRendering()

        let launcher = Process()
        launcher.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        launcher.arguments = ["-n", targetApp.path, "--args", "--hold", "4", "--ready-marker", markerURL.path]
        try? launcher.run()
        launcher.waitUntilExit()

        var entered = false
        let deadline = Date().addingTimeInterval(10.0)
        while Date() < deadline {
            if FileManager.default.fileExists(atPath: markerURL.path) {
                entered = true
                break
            }
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.05))
        }

        // Wait briefly for Space animation to finish and render frames over fullscreen.
        RunLoop.main.run(until: Date().addingTimeInterval(1.0))

        let visibleFS = panelManager.slots.allSatisfy { $0.panel.isVisible }
        let activeSpaceFS = panelManager.slots.allSatisfy { $0.panel.isOnActiveSpace }
        let nonActivating = !NSApp.isActive && panelManager.slots.allSatisfy { !$0.panel.isKeyWindow && !$0.panel.isMainWindow }
        let clickThrough = panelManager.slots.allSatisfy { $0.panel.ignoresMouseEvents }

        let shotURL = outDir.appendingPathComponent("04_fullscreen_overlay.png")
        var edgeBrightness = 0.0
        if let img = ScreenShareVerifier.captureViaScreencaptureCLI(outputURL: shotURL) {
            edgeBrightness = meanEdgeLuminance(img)
        }

        // Wait for fullscreen helper to exit and return to desktop Space.
        RunLoop.main.run(until: Date().addingTimeInterval(5.2))
        let visibleDesktop = panelManager.slots.allSatisfy { $0.panel.isVisible && $0.panel.isOnActiveSpace }

        panelManager.enterSilentIdle()
        panelManager.setHideFromScreenShare(origHidden)

        // Dark fullscreen background is ~(20, 23, 33) -> mean luma ~23; with neon glow edge luma is much higher (>45).
        let passed = entered && visibleFS && activeSpaceFS && nonActivating && clickThrough && visibleDesktop && edgeBrightness > 38.0
        let note = String(
            format: "entered=%@ visFS=%@ activeSpaceFS=%@ nonActivating=%@ clickThrough=%@ visDesktop=%@ edgeLuma=%.1f",
            entered ? "Y" : "N", visibleFS ? "Y" : "N", activeSpaceFS ? "Y" : "N",
            nonActivating ? "Y" : "N", clickThrough ? "Y" : "N", visibleDesktop ? "Y" : "N", edgeBrightness
        )
        logger.log("fullscreen_check passed=\(passed) \(note)")
        return FullscreenCheckResult(
            enteredFullscreen: entered,
            panelsVisibleOverFullscreen: visibleFS,
            panelsOnActiveSpaceOverFullscreen: activeSpaceFS,
            appRemainedNonActivating: nonActivating,
            panelsClickThrough: clickThrough,
            edgeMeanBrightnessOverDarkFullscreen: edgeBrightness,
            panelsVisibleAfterReturningToDesktop: visibleDesktop,
            passed: passed,
            note: note
        )
    }

    private func meanEdgeLuminance(_ image: CGImage) -> Double {
        let width = image.width
        let height = image.height
        let bytesPerRow = width * 4
        var buf = [UInt8](repeating: 0, count: height * bytesPerRow)
        let cs = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: &buf, width: width, height: height,
            bitsPerComponent: 8, bytesPerRow: bytesPerRow,
            space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return 0 }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))

        let border = min(32, min(width, height) / 8)
        var sum = 0.0
        var count = 0
        for y in stride(from: 0, to: height, by: 2) {
            let isEdgeY = (y < border) || (y >= height - border)
            for x in stride(from: 0, to: width, by: 2) {
                if !isEdgeY && x >= border && x < width - border { continue }
                let idx = y * bytesPerRow + x * 4
                let luma = 0.299 * Double(buf[idx]) + 0.587 * Double(buf[idx + 1]) + 0.114 * Double(buf[idx + 2])
                sum += luma
                count += 1
            }
        }
        return count > 0 ? sum / Double(count) : 0
    }

    private func captureVisualScreenshots(outDir: URL) {
        let origHidden = panelManager.isHiddenFromScreenShare
        // Temporarily allow screen capture solely to take visual evidence screenshots.
        panelManager.setHideFromScreenShare(false)

        panelManager.updateSettings { s in
            s.style = .g1Pulse
            s.palette = .lyrelight
            s.notchMode = config.notchMode
            s.showNotchPill = true
            s.geometry = .borderFrame
            s.intensity = 1.15
        }
        panelManager.renderSingleFrameNow(forceNonSilent: true)
        RunLoop.main.run(until: Date().addingTimeInterval(0.4))
        _ = ScreenShareVerifier.captureViaScreencaptureCLI(
            outputURL: outDir.appendingPathComponent("02_g1_pulse_notch.png")
        )

        panelManager.updateSettings { s in
            s.style = .g8Aurora
            s.palette = .aurora
            s.notchMode = config.notchMode
            s.showNotchPill = true
            s.geometry = .borderFrame
            s.intensity = 1.15
        }
        panelManager.renderSingleFrameNow(forceNonSilent: true)
        RunLoop.main.run(until: Date().addingTimeInterval(0.4))
        _ = ScreenShareVerifier.captureViaScreencaptureCLI(
            outputURL: outDir.appendingPathComponent("03_g8_aurora_notch.png")
        )

        panelManager.setHideFromScreenShare(origHidden)
    }

    private func runPhase(
        name: String,
        style: GlowStyle,
        palette: ColorPalette,
        geometry: GeometryMode,
        renderScale: CGFloat,
        envelope: EnvelopeMode,
        duration: TimeInterval
    ) -> PhaseResult {
        logger.log("=== Phase Start: \(name) duration=\(duration)s fps=\(config.targetFPS) scale=\(renderScale) displays=\(panelManager.slots.count) ===")

        envelopeGenerator.mode = envelope
        panelManager.updateSettings { s in
            s.style = style
            s.palette = palette
            s.geometry = geometry
            s.renderScale = renderScale
            s.notchMode = config.notchMode
            s.showNotchPill = config.showNotchPill
            s.targetFPS = config.targetFPS
            s.intensity = config.intensity
            s.thicknessScale = config.thicknessScale
        }
        panelManager.startRendering()

        // Warmup for 1.5s so Metal pipelines & display links settle.
        RunLoop.main.run(until: Date().addingTimeInterval(1.5))

        panelManager.telemetry.reset()
        let startUsage = ProcessUsageSnapshot.capture()

        RunLoop.main.run(until: Date().addingTimeInterval(duration))

        let endUsage = ProcessUsageSnapshot.capture()
        let snap = panelManager.telemetry.snapshot()

        // Allow in-flight GPU completion handlers ~150 ms to report.
        panelManager.enterSilentIdle()
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        let snapWithGpu = panelManager.telemetry.snapshot()

        let wall = max(0.001, endUsage.wallTime - startUsage.wallTime)
        let dUser = max(0.0, endUsage.userCpuSec - startUsage.userCpuSec)
        let dSys = max(0.0, endUsage.sysCpuSec - startUsage.sysCpuSec)
        let cpuPct = ((dUser + dSys) / wall) * 100.0
        let displayCount = max(1, panelManager.slots.count)
        let fpsPerDisplay = Double(snap.commandBuffersSubmitted) / wall / Double(displayCount)

        let res = PhaseResult(
            name: name,
            style: style.rawValue,
            geometry: geometry.rawValue,
            renderScale: Double(renderScale),
            displayCount: displayCount,
            targetFPS: config.targetFPS,
            durationSeconds: wall,
            processCpuPercent: cpuPct,
            userCpuSeconds: dUser,
            sysCpuSeconds: dSys,
            rssMB: endUsage.rssMB,
            callbacksFired: snap.callbacksFired,
            commandBuffersSubmitted: snap.commandBuffersSubmitted,
            drawableTimeouts: snap.drawableTimeouts,
            effectiveFPSPerDisplay: fpsPerDisplay,
            cpuEncodeMs: PercentileStats.compute(snap.cpuEncodeSamplesMs),
            gpuExecMs: PercentileStats.compute(snapWithGpu.gpuExecSamplesMs),
            frameIntervalMs: PercentileStats.compute(snap.frameIntervalSamplesMs)
        )

        logger.log(
            String(
                format: "phase_done name=\"%@\" cpu=%.3f%% (u=%.3fs s=%.3fs) rss=%.1fMB fps/disp=%.1f cbs=%d encode_p50=%.3fms encode_p95=%.3fms gpu_p50=%.3fms gpu_p95=%.3fms",
                res.name, res.processCpuPercent, res.userCpuSeconds, res.sysCpuSeconds,
                res.rssMB, res.effectiveFPSPerDisplay, res.callbacksFired,
                res.cpuEncodeMs.p50, res.cpuEncodeMs.p95,
                res.gpuExecMs.p50, res.gpuExecMs.p95
            )
        )
        return res
    }

    private func runSilentIdlePhase(duration: TimeInterval) -> PhaseResult {
        logger.log("=== Phase Start: Silent Idle (PF-03, zero callbacks) duration=\(duration)s ===")
        envelopeGenerator.mode = .silent
        panelManager.enterSilentIdle()

        // Wait 0.5s for clear frame to present and display links to finish invalidating.
        RunLoop.main.run(until: Date().addingTimeInterval(0.5))
        panelManager.telemetry.reset()

        let linkRunning = panelManager.anyDisplayLinkRunning
        logger.log("silent_idle_precheck anyDisplayLinkRunning=\(linkRunning)")

        let startUsage = ProcessUsageSnapshot.capture()
        RunLoop.main.run(until: Date().addingTimeInterval(duration))
        let endUsage = ProcessUsageSnapshot.capture()
        let snap = panelManager.telemetry.snapshot()

        let wall = max(0.001, endUsage.wallTime - startUsage.wallTime)
        let dUser = max(0.0, endUsage.userCpuSec - startUsage.userCpuSec)
        let dSys = max(0.0, endUsage.sysCpuSec - startUsage.sysCpuSec)
        let cpuPct = ((dUser + dSys) / wall) * 100.0

        let res = PhaseResult(
            name: "Silent Idle (PF-03)",
            style: "silent",
            geometry: "none",
            renderScale: Double(config.renderScale),
            displayCount: max(1, panelManager.slots.count),
            targetFPS: 0,
            durationSeconds: wall,
            processCpuPercent: cpuPct,
            userCpuSeconds: dUser,
            sysCpuSeconds: dSys,
            rssMB: endUsage.rssMB,
            callbacksFired: snap.callbacksFired,
            commandBuffersSubmitted: snap.commandBuffersSubmitted,
            drawableTimeouts: snap.drawableTimeouts,
            effectiveFPSPerDisplay: 0.0,
            cpuEncodeMs: PercentileStats.compute([]),
            gpuExecMs: PercentileStats.compute([]),
            frameIntervalMs: PercentileStats.compute([])
        )

        logger.log(
            String(
                format: "silent_idle_done cpu=%.4f%% (u=%.4fs s=%.4fs) rss=%.1fMB callbacks=%d cmdBufs=%d anyDisplayLinkRunning=%@",
                res.processCpuPercent, res.userCpuSeconds, res.sysCpuSeconds,
                res.rssMB, res.callbacksFired, res.commandBuffersSubmitted,
                panelManager.anyDisplayLinkRunning ? "true" : "false"
            )
        )
        return res
    }

    private func collectDisplayInfos() -> [DisplayInfo] {
        panelManager.slots.enumerated().map { idx, slot in
            let s = slot.screen
            return DisplayInfo(
                index: idx,
                widthPt: Double(s.frame.width),
                heightPt: Double(s.frame.height),
                backingScale: Double(s.backingScaleFactor),
                pixelWidth: Int((s.frame.width * s.backingScaleFactor).rounded()),
                pixelHeight: Int((s.frame.height * s.backingScaleFactor).rounded()),
                maxFPS: s.maximumFramesPerSecond,
                safeAreaTopPt: Double(s.safeAreaInsets.top),
                isSimulated: slot.isSimulated
            )
        }
    }

    private func writeReport(_ report: BenchmarkReport, to outDir: URL) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let jsonData = try? encoder.encode(report) {
            try? jsonData.write(to: outDir.appendingPathComponent("metrics.json"))
        }

        var lines: [String] = []
        lines.append("=== Spike S2: Metal Edge-Glow Benchmark Report ===")
        lines.append("Timestamp:      \(report.timestamp)")
        lines.append("macOS:          \(report.macOSVersion)")
        lines.append("Hardware:       \(report.hardwareModel) (\(report.cpuCount) CPUs)")
        lines.append("Metal GPU:      \(report.metalDeviceName) (unifiedMemory=\(report.hasUnifiedMemory))")
        lines.append("Displays (\(report.displays.count)):")
        for d in report.displays {
            lines.append("  [\(d.index)] \(Int(d.widthPt))x\(Int(d.heightPt)) pt @\(Int(d.backingScale))x (\(d.pixelWidth)x\(d.pixelHeight) px) maxFPS=\(d.maxFPS) safeAreaTop=\(d.safeAreaTopPt) simulated=\(d.isSimulated)")
        }
        lines.append("")
        lines.append("--- Performance Phases ---")
        for p in report.phases {
            let paddedName = p.name.padding(toLength: 28, withPad: " ", startingAt: 0)
            lines.append(String(
                format: "%@ | CPU=%6.2f%% (u=%.3fs s=%.3fs) | RSS=%5.1f MB | FPS/disp=%5.1f | cbs=%4d | enc p50/p95/max=%.3f/%.3f/%.3f ms | gpu p50/p95/max=%.3f/%.3f/%.3f ms (n=%d)",
                paddedName,
                p.processCpuPercent, p.userCpuSeconds, p.sysCpuSeconds,
                p.rssMB, p.effectiveFPSPerDisplay, p.callbacksFired,
                p.cpuEncodeMs.p50, p.cpuEncodeMs.p95, p.cpuEncodeMs.max,
                p.gpuExecMs.p50, p.gpuExecMs.p95, p.gpuExecMs.max, p.gpuExecMs.count
            ))
        }
        if !report.screenShareResults.isEmpty {
            lines.append("")
            lines.append("--- FR-LD-08 Screen Share Exclusion ---")
            for r in report.screenShareResults {
                let paddedMethod = r.method.padding(toLength: 38, withPad: " ", startingAt: 0)
                lines.append(String(
                    format: "%@ | visibleDiff=%5.2f | hiddenDiff=%5.2f | CGWin vis=%d hid=%d | %@ | %@",
                    paddedMethod,
                    r.visibleControlEdgeDiff, r.hiddenProtectedEdgeDiff,
                    r.visibleWindowCountInWindowList, r.hiddenWindowCountInWindowList,
                    r.passed ? "PASS" : "FAIL",
                    r.note
                ))
            }
        }
        if let fs = report.fullscreenResult {
            lines.append("")
            lines.append("--- Fullscreen & Spaces Verification ---")
            lines.append("Result: \(fs.passed ? "PASS" : "FAIL") | \(fs.note)")
        }
        let text = lines.joined(separator: "\n") + "\n"
        try? text.write(to: outDir.appendingPathComponent("report.txt"), atomically: true, encoding: .utf8)
        logger.log("\n" + text)
    }

    private func sysctlString(_ name: String) -> String? {
        var size: Int = 0
        guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0 else { return nil }
        var buf = [CChar](repeating: 0, count: size)
        guard sysctlbyname(name, &buf, &size, nil, 0) == 0 else { return nil }
        return String(cString: buf)
    }
}
