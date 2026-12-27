import AppKit
import CoreAudio
import Darwin
import Foundation

final class SpikeLogger {
    private let fileHandle: FileHandle?
    private let lock = NSLock()
    private let formatter: ISO8601DateFormatter

    init(path: String?) {
        formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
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
        let line = "[\(formatter.string(from: Date()))] \(message)\n"
        if let data = line.data(using: .utf8) {
            FileHandle.standardOutput.write(data)
            fileHandle?.write(data)
            try? fileHandle?.synchronize()
        }
    }
}

enum RunMode: String {
    case live
    case latencyProbe = "latency-probe"
    case recoveryWatch = "recovery-watch"
    case emitKicks = "emit-kicks"
    case listDevices = "list-devices"
}

struct CliConfig {
    var mode: RunMode = .live
    var durationSec: Double = 15.0
    var bufferFrames: UInt32 = 256
    var probeKicks: UInt32 = 12
    var probeIntervalSec: Double = 1.0
    var logPath: String? = ProcessInfo.processInfo.environment["LYRELIGHT_S1_LOG"]
    var includeSelf: Bool = false

    static func parse(_ args: [String]) -> CliConfig {
        var cfg = CliConfig()
        var i = 1
        while i < args.count {
            switch args[i] {
            case "--live":
                cfg.mode = .live
                i += 1
            case "--latency-probe":
                cfg.mode = .latencyProbe
                i += 1
            case "--recovery-watch":
                cfg.mode = .recoveryWatch
                cfg.durationSec = 120.0
                i += 1
            case "--emit-kicks":
                cfg.mode = .emitKicks
                i += 1
            case "--list-devices":
                cfg.mode = .listDevices
                i += 1
            case "--duration" where i + 1 < args.count:
                cfg.durationSec = Double(args[i + 1]) ?? cfg.durationSec
                i += 2
            case "--buffer-frames" where i + 1 < args.count:
                cfg.bufferFrames = UInt32(args[i + 1]) ?? cfg.bufferFrames
                i += 2
            case "--kicks" where i + 1 < args.count:
                cfg.probeKicks = UInt32(args[i + 1]) ?? cfg.probeKicks
                i += 2
            case "--interval" where i + 1 < args.count:
                cfg.probeIntervalSec = Double(args[i + 1]) ?? cfg.probeIntervalSec
                i += 2
            case "--log" where i + 1 < args.count:
                cfg.logPath = args[i + 1]
                i += 2
            case "--include-self":
                cfg.includeSelf = true
                i += 1
            default:
                i += 1
            }
        }
        return cfg
    }
}

struct ProcessCpuSample {
    let wallNs: UInt64
    let userSec: Double
    let sysSec: Double
    var totalCpuSec: Double { userSec + sysSec }

    static func take() -> ProcessCpuSample {
        var ru = rusage()
        getrusage(RUSAGE_SELF, &ru)
        let user = Double(ru.ru_utime.tv_sec) + Double(ru.ru_utime.tv_usec) / 1_000_000.0
        let sys = Double(ru.ru_stime.tv_sec) + Double(ru.ru_stime.tv_usec) / 1_000_000.0
        return ProcessCpuSample(wallNs: lyre_mach_now_ns(), userSec: user, sysSec: sys)
    }

    func cpuPercent(since earlier: ProcessCpuSample) -> Double {
        let wallSec = Double(wallNs &- earlier.wallNs) / 1_000_000_000.0
        guard wallSec > 0 else { return 0 }
        return ((totalCpuSec - earlier.totalCpuSec) / wallSec) * 100.0
    }
}

func currentRssMB() -> Double {
    var info = mach_task_basic_info()
    var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size / MemoryLayout<natural_t>.size)
    let kr = withUnsafeMutablePointer(to: &info) { ptr in
        ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
            task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), intPtr, &count)
        }
    }
    return kr == KERN_SUCCESS ? Double(info.resident_size) / (1024.0 * 1024.0) : 0.0
}

func percentile(_ sorted: [Double], _ p: Double) -> Double {
    guard !sorted.isEmpty else { return 0 }
    let idx = Int(((p / 100.0) * Double(sorted.count - 1)).rounded())
    return sorted[min(max(idx, 0), sorted.count - 1)]
}

struct PendingKick {
    let index: UInt32
    let writeHostNs: UInt64
    let presentHostNs: UInt64
    var matchedEnvCross = false
    var matchedBeat = false
    var envCrossHostNs: UInt64 = 0
    var beatHostNs: UInt64 = 0
    var tapIoHostNs: UInt64 = 0
}

final class SpikeCoordinator: NSObject, NSApplicationDelegate {
    private let config: CliConfig
    private let logger: SpikeLogger

    private var ringBuffer: OpaquePointer?
    private var dspEngine: OpaquePointer?
    private var tapManager: ProcessTapManager?
    private let dspLock = NSLock()

    private var dspThread: Thread?
    private var keepRunning = true
    private var emitterProcess: Process?

    private let kickLock = NSLock()
    private var pendingKicks: [PendingKick] = []

    // Telemetry accumulators
    private var totalHops: UInt64 = 0
    private var totalBeats: UInt64 = 0
    private var dspComputeNsSum: UInt64 = 0
    private var dspComputeNsMax: UInt64 = 0
    private var tapToEnvMsSamples: [Double] = []
    private var cpuStart = ProcessCpuSample.take()
    private var allocViolationsStart: UInt64 = 0

    init(config: CliConfig, logger: SpikeLogger) {
        self.config = config
        self.logger = logger
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        logger.log(
            "s1_launch pid=\(ProcessInfo.processInfo.processIdentifier) mode=\(config.mode.rawValue) duration=\(config.durationSec)s bufferFrames=\(config.bufferFrames)"
        )

        let rb = lyre_rb_new(32_768)
        guard let rb else {
            logger.log("fatal: lyre_rb_new returned nil")
            NSApp.terminate(nil)
            return
        }
        ringBuffer = rb

        let defaultCfg = lyre_dsp_default_config(48_000)
        dspEngine = lyre_dsp_new(defaultCfg)
        allocViolationsStart = lyre_dsp_alloc_violations()

        let manager = ProcessTapManager(
            ringBuffer: rb,
            desiredBufferFrames: config.bufferFrames,
            excludeSelf: !config.includeSelf,
            logger: { [weak self] msg in self?.logger.log(msg) },
            onSampleRateChanged: { [weak self] newSR in
                self?.reconfigureDsp(sampleRate: UInt32(newSR.rounded()))
            }
        )
        tapManager = manager

        do {
            let info = try manager.start()
            logger.log(
                "pipeline_ready output=\"\(info.outputDeviceName)\" sr=\(Int(info.sampleRate)) buf=\(info.bufferFrames) (\(String(format: "%.2f", Double(info.bufferFrames) * 1000.0 / info.sampleRate))ms)"
            )
        } catch {
            logger.log("tap_start_failed error=\(error.localizedDescription)")
            cleanup()
            exit(1)
        }

        cpuStart = ProcessCpuSample.take()
        startDspConsumerThread()

        if config.mode == .latencyProbe {
            startChildKickEmitter()
        }

        let totalRunSec = config.mode == .latencyProbe
            ? (Double(config.probeKicks) * config.probeIntervalSec + 2.5)
            : config.durationSec

        DispatchQueue.main.asyncAfter(deadline: .now() + totalRunSec) { [weak self] in
            self?.finishAndSummarize()
        }

        // Periodic 2-second heartbeat
        Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            self?.logHeartbeat()
        }
    }

    private func reconfigureDsp(sampleRate: UInt32) {
        dspLock.lock()
        defer { dspLock.unlock() }
        if let old = dspEngine {
            lyre_dsp_free(old)
        }
        let cfg = lyre_dsp_default_config(sampleRate)
        dspEngine = lyre_dsp_new(cfg)
        logger.log("dsp_configured sr=\(cfg.sample_rate) win=\(cfg.window_size) fft=\(cfg.fft_size) hop=\(cfg.hop_size)")
    }

    private func startDspConsumerThread() {
        let thread = Thread { [weak self] in
            guard let self else { return }
            var res = LyreDspFrameResult()
            var lastTapHostNs: UInt64 = 0

            while self.keepRunning {
                var hops: UInt32 = 0
                self.dspLock.lock()
                if let eng = self.dspEngine, let rb = self.ringBuffer {
                    hops = lyre_dsp_drain_rb(eng, rb, &res, &lastTapHostNs)
                }
                self.dspLock.unlock()

                if hops > 0 {
                    let envReadyNs = lyre_mach_now_ns()
                    self.totalHops += UInt64(hops)
                    self.dspComputeNsSum += res.process_time_ns
                    let perHopNs = res.process_time_ns / UInt64(hops)
                    if perHopNs > self.dspComputeNsMax {
                        self.dspComputeNsMax = perHopNs
                    }
                    if res.beat_detected != 0 {
                        self.totalBeats += 1
                    }
                    if lastTapHostNs > 0 && envReadyNs >= lastTapHostNs {
                        let tapToEnvMs = Double(envReadyNs - lastTapHostNs) / 1_000_000.0
                        if self.tapToEnvMsSamples.count < 50_000 {
                            self.tapToEnvMsSamples.append(tapToEnvMs)
                        }
                    }

                    if self.config.mode == .latencyProbe {
                        self.matchProbeKicks(res: res, envReadyNs: envReadyNs, tapHostNs: lastTapHostNs)
                    }
                } else {
                    // 1 ms sleep keeps ring-buffer wake latency < 1 ms with near-zero CPU usage.
                    usleep(1_000)
                }
            }
        }
        thread.name = "LyrelightS1DspThread"
        thread.qualityOfService = .userInteractive
        dspThread = thread
        thread.start()
    }

    private func startChildKickEmitter() {
        let exePath = CommandLine.arguments[0]
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: exePath)
        proc.arguments = [
            "--emit-kicks",
            "--kicks", "\(config.probeKicks)",
            "--interval", "\(config.probeIntervalSec)",
        ]
        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe

        outPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
                return
            }
            guard let text = String(data: data, encoding: .utf8) else { return }
            for rawLine in text.split(separator: "\n") {
                let line = String(rawLine)
                if line.hasPrefix("KICK ") {
                    let parts = line.split(separator: " ")
                    if parts.count == 4,
                       let idx = UInt32(parts[1]),
                       let writeNs = UInt64(parts[2]),
                       let presentNs = UInt64(parts[3]) {
                        self?.kickLock.lock()
                        self?.pendingKicks.append(
                            PendingKick(index: idx, writeHostNs: writeNs, presentHostNs: presentNs)
                        )
                        self?.kickLock.unlock()
                    }
                } else {
                    self?.logger.log("emitter: \(line)")
                }
            }
        }
        errPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
                return
            }
            if let text = String(data: data, encoding: .utf8) {
                self?.logger.log("emitter_err: \(text.trimmingCharacters(in: .whitespacesAndNewlines))")
            }
        }

        do {
            try proc.run()
            emitterProcess = proc
            logger.log("emitter_spawned pid=\(proc.processIdentifier)")
        } catch {
            logger.log("emitter_spawn_failed error=\(error.localizedDescription)")
        }
    }

    private func matchProbeKicks(res: LyreDspFrameResult, envReadyNs: UInt64, tapHostNs: UInt64) {
        kickLock.lock()
        defer { kickLock.unlock() }
        for idx in pendingKicks.indices {
            let k = pendingKicks[idx]
            if envReadyNs < k.writeHostNs { continue }
            let sinceWriteMs = Double(envReadyNs - k.writeHostNs) / 1_000_000.0
            if sinceWriteMs > 250.0 { continue }

            if !k.matchedEnvCross && res.envelope >= 0.40 {
                pendingKicks[idx].matchedEnvCross = true
                pendingKicks[idx].envCrossHostNs = envReadyNs
                pendingKicks[idx].tapIoHostNs = tapHostNs
            }
            if !k.matchedBeat && res.beat_detected != 0 {
                pendingKicks[idx].matchedBeat = true
                pendingKicks[idx].beatHostNs = envReadyNs
                if pendingKicks[idx].tapIoHostNs == 0 {
                    pendingKicks[idx].tapIoHostNs = tapHostNs
                }
            }
        }
    }

    private func logHeartbeat() {
        guard let manager = tapManager else { return }
        let snap = manager.snapshotRtStats()
        let cpuPct = ProcessCpuSample.take().cpuPercent(since: cpuStart)
        let violations = lyre_dsp_alloc_violations() - allocViolationsStart
        logger.log(
            "heartbeat cbs=\(snap.callback_count) nonZeroCbs=\(snap.non_zero_callbacks) frames=\(snap.frames_captured) dropped=\(snap.frames_dropped) peak=\(String(format: "%.4f", snap.peak_abs)) hops=\(totalHops) beats=\(totalBeats) cpu=\(String(format: "%.2f", cpuPct))% rss=\(String(format: "%.1f", currentRssMB()))MB allocViolations=\(violations)"
        )
    }

    private func finishAndSummarize() {
        keepRunning = false
        emitterProcess?.terminate()
        usleep(50_000)

        let cpuEnd = ProcessCpuSample.take()
        let wallSec = Double(cpuEnd.wallNs &- cpuStart.wallNs) / 1_000_000_000.0
        let totalCpuPct = cpuEnd.cpuPercent(since: cpuStart)
        let snap = tapManager?.snapshotRtStats() ?? LyreRtSnapshot()
        let violations = lyre_dsp_alloc_violations() - allocViolationsStart
        let rbDropped = ringBuffer.map { lyre_rb_dropped($0) } ?? 0

        let tapToEnvSorted = tapToEnvMsSamples.sorted()
        let avgDspUs = totalHops > 0 ? (Double(dspComputeNsSum) / Double(totalHops) / 1000.0) : 0.0

        logger.log("=== Spike S1 Live Summary ===")
        logger.log("WallDuration: \(String(format: "%.2f", wallSec)) s")
        logger.log(
            "CoreAudioTap: callbacks=\(snap.callback_count) nonZero=\(snap.non_zero_callbacks) frames=\(snap.frames_captured) dropped=\(snap.frames_dropped) rbDropped=\(rbDropped) ioProcAvgUs=\(String(format: "%.2f", Double(snap.avg_callback_duration_ns) / 1000.0)) ioProcMaxUs=\(String(format: "%.2f", Double(snap.max_callback_duration_ns) / 1000.0))"
        )
        logger.log(
            "DSP: hops=\(totalHops) beats=\(totalBeats) computeAvgUs=\(String(format: "%.2f", avgDspUs)) computeMaxUs=\(String(format: "%.2f", Double(dspComputeNsMax) / 1000.0))"
        )
        logger.log(
            "TapToEnvelopeHandoffMs (ringbuf+wake+DSP): p50=\(String(format: "%.2f", percentile(tapToEnvSorted, 50))) p95=\(String(format: "%.2f", percentile(tapToEnvSorted, 95))) p99=\(String(format: "%.2f", percentile(tapToEnvSorted, 99))) (n=\(tapToEnvSorted.count))"
        )
        logger.log(
            "CPU_and_Mem: processCPU=\(String(format: "%.2f", totalCpuPct))% (user=\(String(format: "%.3f", cpuEnd.userSec - cpuStart.userSec))s sys=\(String(format: "%.3f", cpuEnd.sysSec - cpuStart.sysSec))s) rss=\(String(format: "%.1f", currentRssMB()))MB"
        )
        logger.log(
            "PF08_RealTimeSafety: assert_no_alloc_violations=\(violations) status=\(violations == 0 ? "PASS" : "FAIL")"
        )

        if config.mode == .latencyProbe {
            kickLock.lock()
            let kicks = pendingKicks
            kickLock.unlock()

            var envVsPresentMs: [Double] = []
            var envVsWriteMs: [Double] = []
            var beatVsPresentMs: [Double] = []
            var tapCaptureVsPresentMs: [Double] = []

            for k in kicks {
                if k.matchedEnvCross {
                    let vsPresent = (Double(k.envCrossHostNs) - Double(k.presentHostNs)) / 1_000_000.0
                    let vsWrite = (Double(k.envCrossHostNs) - Double(k.writeHostNs)) / 1_000_000.0
                    envVsPresentMs.append(vsPresent)
                    envVsWriteMs.append(vsWrite)
                    if k.tapIoHostNs > 0 {
                        tapCaptureVsPresentMs.append((Double(k.tapIoHostNs) - Double(k.presentHostNs)) / 1_000_000.0)
                    }
                }
                if k.matchedBeat {
                    beatVsPresentMs.append((Double(k.beatHostNs) - Double(k.presentHostNs)) / 1_000_000.0)
                }
            }
            envVsPresentMs.sort()
            envVsWriteMs.sort()
            beatVsPresentMs.sort()
            tapCaptureVsPresentMs.sort()

            logger.log("=== PF-05 End-to-End Live Loopback Latency Probe ===")
            logger.log("KicksEmitted: \(kicks.count), EnvelopeMatched: \(envVsPresentMs.count), BeatMatched: \(beatVsPresentMs.count)")
            if !envVsPresentMs.isEmpty {
                let p50 = percentile(envVsPresentMs, 50)
                let p95 = percentile(envVsPresentMs, 95)
                let maxV = envVsPresentMs.last ?? 0
                logger.log(
                    "AudioPresent->Envelope>=0.40: p50=\(String(format: "%.2f", p50))ms p95=\(String(format: "%.2f", p95))ms max=\(String(format: "%.2f", maxV))ms (SRS<=50ms, M2-20%<=40ms => \(p95 <= 40.0 ? "PASS" : (p95 <= 50.0 ? "SRS_ONLY" : "FAIL")))"
                )
                logger.log(
                    "AudioWrite->Envelope>=0.40:   p50=\(String(format: "%.2f", percentile(envVsWriteMs, 50)))ms p95=\(String(format: "%.2f", percentile(envVsWriteMs, 95)))ms"
                )
                logger.log(
                    "AudioPresent->TapIOProc:      p50=\(String(format: "%.2f", percentile(tapCaptureVsPresentMs, 50)))ms p95=\(String(format: "%.2f", percentile(tapCaptureVsPresentMs, 95)))ms"
                )
            }
            if !beatVsPresentMs.isEmpty {
                logger.log(
                    "AudioPresent->BeatTrigger:    p50=\(String(format: "%.2f", percentile(beatVsPresentMs, 50)))ms p95=\(String(format: "%.2f", percentile(beatVsPresentMs, 95)))ms"
                )
            }
            if envVsPresentMs.isEmpty {
                logger.log("NOTE: 0 kicks matched in tap (if nonZeroCbs==0, System Audio Recording TCC permission was not granted or output device is muted/virtual-silent).")
            }
        }

        if let recoveries = tapManager?.recoveryEvents, !recoveries.isEmpty {
            logger.log("=== RL-02 Recovery Events (\(recoveries.count)) ===")
            for (idx, ev) in recoveries.enumerated() {
                logger.log(
                    "  #\(idx + 1) reason=\(ev.reason) ok=\(ev.succeeded) rebuildMs=\(String(format: "%.1f", ev.rebuildMs)) firstCbMs=\(String(format: "%.1f", ev.firstCallbackMs)) newOutput=\"\(ev.newOutputName)\" sr=\(Int(ev.newSampleRate))"
                )
            }
        }

        cleanup()
        NSApp.terminate(nil)
    }

    private func cleanup() {
        tapManager?.stop()
        dspLock.lock()
        if let eng = dspEngine {
            lyre_dsp_free(eng)
            dspEngine = nil
        }
        dspLock.unlock()
        if let rb = ringBuffer {
            lyre_rb_free(rb)
            ringBuffer = nil
        }
    }
}

let cli = CliConfig.parse(CommandLine.arguments)

switch cli.mode {
case .listDevices:
    let defaultOut = CoreAudioHelper.getDefaultOutputDeviceID()
    let devices = CoreAudioHelper.listOutputDevices()
    print("DefaultOutputDeviceID: \(defaultOut)")
    print("OutputDevices (\(devices.count)):")
    for d in devices {
        let star = d.id == defaultOut ? "*" : " "
        print(" \(star) id=\(d.id) name=\"\(d.name)\" uid=\"\(d.uid)\" sr=\(Int(d.sampleRate)) ch=\(d.outputChannels)")
    }
    exit(0)

case .emitKicks:
    exit(ImpulseEmitterRunner.run(kicks: cli.probeKicks, intervalSec: cli.probeIntervalSec))

case .live, .latencyProbe, .recoveryWatch:
    let logger = SpikeLogger(path: cli.logPath)
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    let coordinator = SpikeCoordinator(config: cli, logger: logger)
    app.delegate = coordinator
    app.run()
}
