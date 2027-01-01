import AppKit
import Foundation

/// Tiny regular Cocoa app that opens a dark window and enters a native macOS Fullscreen Space
/// so Spike S2 can verify its accessory NSPanel overlay renders above fullscreen apps & Spaces.
final class FullscreenTargetDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private var window: NSWindow!
    private let holdSeconds: TimeInterval
    private let readyMarkerPath: String?

    init(holdSeconds: TimeInterval, readyMarkerPath: String?) {
        self.holdSeconds = holdSeconds
        self.readyMarkerPath = readyMarkerPath
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let frame = NSRect(x: 120, y: 120, width: 800, height: 500)
        window = NSWindow(
            contentRect: frame,
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = "Lyrelight S2 Fullscreen Target App"
        window.collectionBehavior = [.fullScreenPrimary]
        window.backgroundColor = NSColor(calibratedRed: 0.08, green: 0.09, blue: 0.13, alpha: 1.0)
        window.delegate = self

        let label = NSTextField(labelWithString: "FULLSCREEN TARGET SPACE\nVerify Metal Edge-Glow floats above this Space\nand clicks pass through cleanly")
        label.alignment = .center
        label.font = NSFont.systemFont(ofSize: 28, weight: .semibold)
        label.textColor = NSColor(white: 0.85, alpha: 0.9)
        label.translatesAutoresizingMaskIntoConstraints = false

        let content = NSView(frame: frame)
        content.wantsLayer = true
        content.layer?.backgroundColor = NSColor(calibratedRed: 0.08, green: 0.09, blue: 0.13, alpha: 1.0).cgColor
        content.addSubview(label)
        NSLayoutConstraint.activate([
            label.centerXAnchor.constraint(equalTo: content.centerXAnchor),
            label.centerYAnchor.constraint(equalTo: content.centerYAnchor),
        ])
        window.contentView = content
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
            self?.window.toggleFullScreen(nil)
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + holdSeconds + 4.0) {
            NSApp.terminate(nil)
        }
    }

    func windowDidEnterFullScreen(_ notification: Notification) {
        if let marker = readyMarkerPath {
            try? "entered_fullscreen\n".write(toFile: marker, atomically: true, encoding: .utf8)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + holdSeconds) { [weak self] in
            self?.window.toggleFullScreen(nil)
        }
    }

    func windowDidExitFullScreen(_ notification: Notification) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            NSApp.terminate(nil)
        }
    }
}

var holdSec: TimeInterval = 6.0
var markerPath: String? = nil
var idx = 1
while idx < CommandLine.arguments.count {
    switch CommandLine.arguments[idx] {
    case "--hold" where idx + 1 < CommandLine.arguments.count:
        holdSec = TimeInterval(CommandLine.arguments[idx + 1]) ?? 6.0
        idx += 2
    case "--ready-marker" where idx + 1 < CommandLine.arguments.count:
        markerPath = CommandLine.arguments[idx + 1]
        idx += 2
    default:
        idx += 1
    }
}

let app = NSApplication.shared
app.setActivationPolicy(.regular)
let delegate = FullscreenTargetDelegate(holdSeconds: holdSec, readyMarkerPath: markerPath)
app.delegate = delegate
app.run()
