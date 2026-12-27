import AppKit
import CoreGraphics
import Foundation
import SwiftUI

final class SpikeLogger {
    private let fileHandle: FileHandle?
    private let isoFormatter: ISO8601DateFormatter

    init(path: String?) {
        isoFormatter = ISO8601DateFormatter()
        isoFormatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]

        if let path {
            FileManager.default.createFile(atPath: path, contents: nil)
            fileHandle = FileHandle(forWritingAtPath: path)
            fileHandle?.seekToEndOfFile()
        } else {
            fileHandle = nil
        }
    }

    func log(_ message: String) {
        let line = "[\(isoFormatter.string(from: Date()))] \(message)\n"
        if let data = line.data(using: .utf8) {
            FileHandle.standardOutput.write(data)
            fileHandle?.write(data)
            try? fileHandle?.synchronize()
        }
    }
}

struct SpikeConfig {
    var logPath: String? = ProcessInfo.processInfo.environment["LYRELIGHT_S4_LOG"]
    var spaceLevel: Int32 = Int32(ProcessInfo.processInfo.environment["LYRELIGHT_S4_LEVEL"] ?? "") ?? SkyLightSpaceLevel.notificationCenterAtScreenLock.rawValue
    var durationSeconds: TimeInterval = TimeInterval(ProcessInfo.processInfo.environment["LYRELIGHT_S4_DURATION"] ?? "") ?? 0
    var clickThrough: Bool = (ProcessInfo.processInfo.environment["LYRELIGHT_S4_INTERACTIVE"] != "1")

    static func parse(arguments: [String]) -> SpikeConfig {
        var config = SpikeConfig()
        var idx = 1
        while idx < arguments.count {
            let arg = arguments[idx]
            switch arg {
            case "--log" where idx + 1 < arguments.count:
                config.logPath = arguments[idx + 1]
                idx += 2
            case "--space-level" where idx + 1 < arguments.count:
                if let parsed = Int32(arguments[idx + 1]) {
                    config.spaceLevel = parsed
                }
                idx += 2
            case "--duration" where idx + 1 < arguments.count:
                if let parsed = TimeInterval(arguments[idx + 1]) {
                    config.durationSeconds = parsed
                }
                idx += 2
            case "--interactive":
                config.clickThrough = false
                idx += 1
            default:
                idx += 1
            }
        }
        return config
    }
}

func currentSessionLockState() -> (locked: Bool, secureInputPID: Int?) {
    guard let dict = CGSessionCopyCurrentDictionary() as? [String: Any] else {
        return (false, nil)
    }
    let locked = (dict["CGSSessionScreenIsLocked"] as? Int ?? 0) != 0
    let securePID = dict["kCGSSessionSecureInputPID"] as? Int
    return (locked, securePID)
}

final class LyricOverlayModel: ObservableObject {
    @Published var tick: Int = 0
    @Published var isScreenLocked: Bool = false
    @Published var timestampText: String = ""
    @Published var activeLineIndex: Int = 0
    @Published var activeWordIndex: Int = 0

    let lines: [[String]] = [
        ["Shining", "bright", "along", "the", "screen", "edge"],
        ["Every", "beat", "stays", "live", "on", "lock", "screen"],
        ["แสงไฟริมจอ", "กับเนื้อเพลง", "ที่ขยับตรงจังหวะ"],
    ]

    private let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    func advance(locked: Bool) {
        tick += 1
        isScreenLocked = locked
        timestampText = timeFormatter.string(from: Date())
        let currentWords = lines[activeLineIndex]
        activeWordIndex += 1
        if activeWordIndex >= currentWords.count {
            activeWordIndex = 0
            activeLineIndex = (activeLineIndex + 1) % lines.count
        }
    }
}

struct LockScreenLyricsView: View {
    @ObservedObject var model: LyricOverlayModel
    let spaceLevel: Int32

    var body: some View {
        ZStack(alignment: .bottom) {
            Color.clear

            VStack(spacing: 10) {
                HStack(spacing: 12) {
                    Circle()
                        .fill(model.isScreenLocked ? Color.green : Color.orange)
                        .frame(width: 12, height: 12)
                    Text("LYRELIGHT S4 SKYLIGHT OVERLAY")
                        .font(.system(size: 14, weight: .bold, design: .monospaced))
                        .foregroundStyle(Color.white)
                    Spacer()
                    Text("level=\(spaceLevel) tick=\(model.tick) locked=\(model.isScreenLocked ? "YES" : "NO") \(model.timestampText)")
                        .font(.system(size: 13, weight: .semibold, design: .monospaced))
                        .foregroundStyle(Color.yellow)
                }

                HStack(spacing: 8) {
                    let words = model.lines[model.activeLineIndex]
                    ForEach(Array(words.enumerated()), id: \.offset) { idx, word in
                        Text(word)
                            .font(.system(size: 32, weight: .heavy, design: .rounded))
                            .foregroundStyle(idx <= model.activeWordIndex ? Color.cyan : Color.white.opacity(0.45))
                    }
                }
                .frame(maxWidth: .infinity, alignment: .center)
            }
            .padding(.horizontal, 28)
            .padding(.vertical, 18)
            .frame(maxWidth: 880)
            .background(
                RoundedRectangle(cornerRadius: 20, style: .continuous)
                    .fill(Color.black.opacity(0.82))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 20, style: .continuous)
                    .stroke(Color(red: 1.0, green: 0.18, blue: 0.47), lineWidth: 3)
            )
            .padding(.bottom, 64)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

final class SpikeAppDelegate: NSObject, NSApplicationDelegate {
    private let config: SpikeConfig
    private let logger: SpikeLogger
    private let model = LyricOverlayModel()
    private var skyLight: SkyLightOperator?
    private var windows: [TopmostWindow] = []
    private var timer: Timer?
    private var lastLockedState: Bool?

    init(config: SpikeConfig, logger: SpikeLogger) {
        self.config = config
        self.logger = logger
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        logger.log("app_launched pid=\(ProcessInfo.processInfo.processIdentifier) bundle=\(Bundle.main.bundlePath) clickThrough=\(config.clickThrough) spaceLevel=\(config.spaceLevel)")

        do {
            let op = try SkyLightOperator(level: config.spaceLevel)
            skyLight = op
            logger.log(
                "skylight_init framework=\(op.report.frameworkPath) connection=\(op.report.connection) space=\(op.report.space) level=\(op.report.requestedLevel) setLevelResult=\(op.report.setLevelResult) showSpacesResult=\(op.report.showSpacesResult)"
            )

            for (index, screen) in NSScreen.screens.enumerated() {
                let window = TopmostWindow(screen: screen, clickThrough: config.clickThrough)
                let view = LockScreenLyricsView(model: model, spaceLevel: config.spaceLevel)
                window.contentViewController = NSHostingController(rootView: view)
                window.setFrame(screen.frame, display: true)
                let delegateResult = op.delegateWindow(window)
                window.orderFrontRegardless()
                windows.append(window)

                logger.log(
                    "window_delegated screenIndex=\(index) frame=\(NSStringFromRect(screen.frame)) windowNumber=\(window.windowNumber) delegateResult=\(delegateResult) isVisible=\(window.isVisible) isOnActiveSpace=\(window.isOnActiveSpace)"
                )
            }
        } catch {
            logger.log("skylight_error error=\(error.localizedDescription)")
            NSApp.terminate(nil)
            return
        }

        timer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            guard let self else { return }
            let state = currentSessionLockState()
            self.model.advance(locked: state.locked)
            if self.lastLockedState != state.locked {
                self.logger.log("lock_state_changed locked=\(state.locked) secureInputPID=\(state.secureInputPID.map(String.init) ?? "nil") tick=\(self.model.tick)")
                self.lastLockedState = state.locked
            }
            if self.model.tick % 5 == 0 || self.model.tick <= 3 {
                let vis = self.windows.map { "\($0.windowNumber):vis=\($0.isVisible):activeSpace=\($0.isOnActiveSpace)" }.joined(separator: ",")
                self.logger.log("heartbeat tick=\(self.model.tick) locked=\(state.locked) windows=[\(vis)]")
            }
        }

        if config.durationSeconds > 0 {
            DispatchQueue.main.asyncAfter(deadline: .now() + config.durationSeconds) { [weak self] in
                self?.logger.log("duration_elapsed seconds=\(self?.config.durationSeconds ?? 0) terminating")
                NSApp.terminate(nil)
            }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        timer?.invalidate()
        logger.log("app_terminated ticks=\(model.tick)")
    }
}

let config = SpikeConfig.parse(arguments: CommandLine.arguments)
let logger = SpikeLogger(path: config.logPath)
let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let delegate = SpikeAppDelegate(config: config, logger: logger)
app.delegate = delegate
app.run()
