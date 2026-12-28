import AppKit
import Foundation

enum GlowStyle: String, CaseIterable {
    case g1Pulse = "g1-pulse"
    case g8Aurora = "g8-aurora"
    case g1Static = "g1-static"

    var shaderId: Float {
        switch self {
        case .g1Pulse: return 0.0
        case .g8Aurora: return 1.0
        case .g1Static: return 2.0
        }
    }

    var displayName: String {
        switch self {
        case .g1Pulse: return "G1 Pulse (Default)"
        case .g8Aurora: return "G8 Aurora (Simplex Noise)"
        case .g1Static: return "G1 Static (Reduce Motion)"
        }
    }
}

enum EnvelopeMode: String, CaseIterable {
    case music = "music"
    case loud = "loud"
    case silent = "silent"
    case cycle = "cycle"
}

enum NotchMode: String, CaseIterable {
    case mock = "mock"
    case real = "real"
    case off = "off"
}

enum GeometryMode: String, CaseIterable {
    case borderFrame = "border-frame"
    case fullscreen = "fullscreen"
}

/// What wakes the renderer up for each frame (ticket #24 levers).
enum FrameDriver: String, CaseIterable {
    /// One `CADisplayLink` per display, rendering on the main thread (the S2 baseline).
    case displayLink = "display-link"
    /// One `CAMetalDisplayLink` per display, scheduled on a dedicated render thread.
    case metalLink = "metal-link"
    /// One `DispatchSourceTimer` for all displays on a background queue, not vsync-locked.
    case sharedTimer = "shared-timer"

    var displayName: String {
        switch self {
        case .displayLink: return "CADisplayLink per display (main thread)"
        case .metalLink: return "CAMetalDisplayLink per display (render thread)"
        case .sharedTimer: return "One shared timer for all displays (background queue)"
        }
    }
}

enum ColorPalette: String, CaseIterable {
    case lyrelight = "lyrelight"
    case aurora = "aurora"
    case sunset = "sunset"
    case ocean = "ocean"

    var displayName: String {
        switch self {
        case .lyrelight: return "Lyrelight Neon (Violet / Magenta / Cyan)"
        case .aurora: return "Aurora Borealis (Emerald / Cyan / Violet)"
        case .sunset: return "Warm Sunset (Amber / Coral / Rose)"
        case .ocean: return "Deep Ocean (Cyan / Indigo / Mint)"
        }
    }

    var colors: (SIMD4<Float>, SIMD4<Float>, SIMD4<Float>) {
        switch self {
        case .lyrelight:
            return (
                SIMD4<Float>(0.55, 0.25, 1.00, 1.0), // electric violet
                SIMD4<Float>(1.00, 0.18, 0.56, 1.0), // neon magenta
                SIMD4<Float>(0.12, 0.88, 1.00, 1.0)  // bright cyan
            )
        case .aurora:
            return (
                SIMD4<Float>(0.02, 0.96, 0.72, 1.0), // emerald teal
                SIMD4<Float>(0.14, 0.80, 1.00, 1.0), // polar cyan
                SIMD4<Float>(0.62, 0.28, 1.00, 1.0)  // aurora violet
            )
        case .sunset:
            return (
                SIMD4<Float>(1.00, 0.56, 0.14, 1.0), // warm amber
                SIMD4<Float>(1.00, 0.24, 0.44, 1.0), // coral rose
                SIMD4<Float>(0.76, 0.22, 0.95, 1.0)  // dusk purple
            )
        case .ocean:
            return (
                SIMD4<Float>(0.05, 0.86, 0.96, 1.0), // cyan
                SIMD4<Float>(0.22, 0.36, 1.00, 1.0), // royal indigo
                SIMD4<Float>(0.10, 0.98, 0.78, 1.0)  // mint
            )
        }
    }
}

enum OverlayWindowLevel: String, CaseIterable {
    case screenSaver = "screensaver"
    case statusBarPlus = "statusbar-plus"
    case statusBar = "statusbar"

    var nsWindowLevel: NSWindow.Level {
        switch self {
        case .screenSaver:
            return NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.screenSaverWindow)))
        case .statusBarPlus:
            return NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.statusWindow)) + 1)
        case .statusBar:
            return .statusBar
        }
    }
}

struct SpikeConfig {
    var mode: RunMode = .interactive
    var style: GlowStyle = .g1Pulse
    var envelopeMode: EnvelopeMode = .music
    var notchMode: NotchMode = .mock
    var showNotchPill: Bool = true
    var geometry: GeometryMode = .borderFrame
    var renderScale: CGFloat = 1.0
    var targetFPS: Int = 60
    var hideFromScreenShare: Bool = true
    var windowLevel: OverlayWindowLevel = .screenSaver
    var intensity: Float = 1.0
    var thicknessScale: Float = 1.0
    var phaseSeconds: TimeInterval = 10.0
    var simulatedDisplays: Int = 0
    var artifactsDir: String = "/tmp/lyrelight-s2-artifacts"
    var logPath: String? = nil
    var verifyScreenShare: Bool = false
    var verifyFullscreen: Bool = false
    var captureScreenshots: Bool = false
    var driver: FrameDriver = .displayLink
    var leanEncode: Bool = false
    var skipEpsilon: Float = 0.0
    var maxDisplays: Int = 0
    var pf02Matrix: Bool = false
    var budgetPercent: Double = 2.4

    enum RunMode: String {
        case interactive
        case benchmark
    }

    static func parse(arguments: [String]) -> SpikeConfig {
        var config = SpikeConfig()
        var idx = 1
        while idx < arguments.count {
            let arg = arguments[idx]
            switch arg {
            case "--benchmark":
                config.mode = .benchmark
                idx += 1
            case "--interactive":
                config.mode = .interactive
                idx += 1
            case "--style" where idx + 1 < arguments.count:
                if let parsed = GlowStyle(rawValue: arguments[idx + 1]) {
                    config.style = parsed
                }
                idx += 2
            case "--envelope" where idx + 1 < arguments.count:
                if let parsed = EnvelopeMode(rawValue: arguments[idx + 1]) {
                    config.envelopeMode = parsed
                }
                idx += 2
            case "--notch" where idx + 1 < arguments.count:
                if let parsed = NotchMode(rawValue: arguments[idx + 1]) {
                    config.notchMode = parsed
                }
                idx += 2
            case "--no-notch-pill":
                config.showNotchPill = false
                idx += 1
            case "--show-notch-pill":
                config.showNotchPill = true
                idx += 1
            case "--geometry" where idx + 1 < arguments.count:
                if let parsed = GeometryMode(rawValue: arguments[idx + 1]) {
                    config.geometry = parsed
                }
                idx += 2
            case "--render-scale" where idx + 1 < arguments.count:
                if let parsed = Double(arguments[idx + 1]), parsed > 0.1, parsed <= 2.0 {
                    config.renderScale = CGFloat(parsed)
                }
                idx += 2
            case "--fps" where idx + 1 < arguments.count:
                if let parsed = Int(arguments[idx + 1]), parsed >= 15, parsed <= 240 {
                    config.targetFPS = parsed
                }
                idx += 2
            case "--allow-screen-capture":
                config.hideFromScreenShare = false
                idx += 1
            case "--hide-screen-share":
                config.hideFromScreenShare = true
                idx += 1
            case "--window-level" where idx + 1 < arguments.count:
                if let parsed = OverlayWindowLevel(rawValue: arguments[idx + 1]) {
                    config.windowLevel = parsed
                }
                idx += 2
            case "--phase-seconds" where idx + 1 < arguments.count:
                if let parsed = Double(arguments[idx + 1]), parsed >= 2.0 {
                    config.phaseSeconds = parsed
                }
                idx += 2
            case "--simulate-displays" where idx + 1 < arguments.count:
                if let parsed = Int(arguments[idx + 1]), parsed >= 0, parsed <= 4 {
                    config.simulatedDisplays = parsed
                }
                idx += 2
            case "--out" where idx + 1 < arguments.count:
                config.artifactsDir = arguments[idx + 1]
                idx += 2
            case "--log" where idx + 1 < arguments.count:
                config.logPath = arguments[idx + 1]
                idx += 2
            case "--verify-screen-share":
                config.verifyScreenShare = true
                idx += 1
            case "--verify-fullscreen":
                config.verifyFullscreen = true
                idx += 1
            case "--capture-screenshots":
                config.captureScreenshots = true
                idx += 1
            case "--intensity" where idx + 1 < arguments.count:
                if let parsed = Float(arguments[idx + 1]) {
                    config.intensity = parsed
                }
                idx += 2
            case "--thickness" where idx + 1 < arguments.count:
                if let parsed = Float(arguments[idx + 1]) {
                    config.thicknessScale = parsed
                }
                idx += 2
            case "--driver" where idx + 1 < arguments.count:
                if let parsed = FrameDriver(rawValue: arguments[idx + 1]) {
                    config.driver = parsed
                }
                idx += 2
            case "--lean":
                config.leanEncode = true
                idx += 1
            case "--skip-epsilon" where idx + 1 < arguments.count:
                if let parsed = Float(arguments[idx + 1]), parsed >= 0 {
                    config.skipEpsilon = parsed
                }
                idx += 2
            case "--max-displays" where idx + 1 < arguments.count:
                if let parsed = Int(arguments[idx + 1]), parsed >= 0 {
                    config.maxDisplays = parsed
                }
                idx += 2
            case "--pf02-matrix":
                config.mode = .benchmark
                config.pf02Matrix = true
                idx += 1
            case "--budget" where idx + 1 < arguments.count:
                if let parsed = Double(arguments[idx + 1]), parsed > 0 {
                    config.budgetPercent = parsed
                }
                idx += 2
            default:
                idx += 1
            }
        }
        return config
    }
}

final class SpikeLogger {
    private let fileHandle: FileHandle?
    private let isoFormatter: ISO8601DateFormatter
    private let lock = NSLock()

    init(path: String?) {
        isoFormatter = ISO8601DateFormatter()
        isoFormatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]

        if let path {
            let url = URL(fileURLWithPath: path)
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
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
        let line = "[\(isoFormatter.string(from: Date()))] \(message)\n"
        if let data = line.data(using: .utf8) {
            FileHandle.standardOutput.write(data)
            fileHandle?.write(data)
            try? fileHandle?.synchronize()
        }
    }
}
