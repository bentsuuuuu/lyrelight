import AppKit
import CoreGraphics
import Foundation
import ImageIO
import ScreenCaptureKit

struct CaptureDiffResult: Codable {
    let method: String
    let visibleControlEdgeDiff: Double
    let hiddenProtectedEdgeDiff: Double
    let hiddenWindowCountInWindowList: Int
    let visibleWindowCountInWindowList: Int
    let passed: Bool
    let note: String
}

/// Verifies FR-LD-08: setting `NSPanel.sharingType = .none` hides the Metal glow
/// overlay from screen capture / screen sharing APIs (ScreenCaptureKit + screencapture).
final class ScreenShareVerifier {
    private let logger: SpikeLogger

    init(logger: SpikeLogger) {
        self.logger = logger
    }

    /// Computes mean absolute RGB difference along a 48 px perimeter strip of two CGImages.
    static func edgeMeanAbsDiff(baseline: CGImage, candidate: CGImage) -> Double {
        guard baseline.width == candidate.width, baseline.height == candidate.height else {
            return -1.0
        }
        let width = baseline.width
        let height = baseline.height
        let bytesPerRow = width * 4
        var bufA = [UInt8](repeating: 0, count: height * bytesPerRow)
        var bufB = [UInt8](repeating: 0, count: height * bytesPerRow)

        let cs = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue

        guard let ctxA = CGContext(
            data: &bufA, width: width, height: height,
            bitsPerComponent: 8, bytesPerRow: bytesPerRow,
            space: cs, bitmapInfo: bitmapInfo
        ), let ctxB = CGContext(
            data: &bufB, width: width, height: height,
            bitsPerComponent: 8, bytesPerRow: bytesPerRow,
            space: cs, bitmapInfo: bitmapInfo
        ) else {
            return -1.0
        }

        let rect = CGRect(x: 0, y: 0, width: width, height: height)
        ctxA.draw(baseline, in: rect)
        ctxB.draw(candidate, in: rect)

        let border = min(48, min(width, height) / 6)
        var sumDiff: Double = 0
        var count: Int = 0

        // Sample every 2nd pixel along the perimeter band for speed.
        for y in stride(from: 0, to: height, by: 2) {
            let isTopOrBot = (y < border) || (y >= height - border)
            for x in stride(from: 0, to: width, by: 2) {
                if !isTopOrBot && x >= border && x < width - border {
                    continue
                }
                let idx = y * bytesPerRow + x * 4
                let dr = abs(Int(bufA[idx]) - Int(bufB[idx]))
                let dg = abs(Int(bufA[idx + 1]) - Int(bufB[idx + 1]))
                let db = abs(Int(bufA[idx + 2]) - Int(bufB[idx + 2]))
                sumDiff += Double(dr + dg + db) / 3.0
                count += 1
            }
        }
        return count > 0 ? sumDiff / Double(count) : 0.0
    }

    static func savePNG(_ image: CGImage, to url: URL) {
        guard let dest = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil) else {
            return
        }
        CGImageDestinationAddImage(dest, image, nil)
        CGImageDestinationFinalize(dest)
    }

    static func loadPNG(from url: URL) -> CGImage? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(src, 0, nil)
    }

    static func captureViaScreencaptureCLI(outputURL: URL) -> CGImage? {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        proc.arguments = ["-x", outputURL.path]
        do {
            try proc.run()
            proc.waitUntilExit()
            guard proc.terminationStatus == 0 else { return nil }
            return loadPNG(from: outputURL)
        } catch {
            return nil
        }
    }

    private final class CaptureBox: @unchecked Sendable {
        private let lock = NSLock()
        private var done = false
        private var image: CGImage?
        private var winCount: Int?
        private var error: String?

        func complete(image: CGImage?, winCount: Int?, error: String?) {
            lock.withLock {
                self.image = image
                self.winCount = winCount
                self.error = error
                self.done = true
            }
        }

        func isDone() -> Bool {
            lock.withLock { done }
        }

        func snapshot() -> (image: CGImage?, winCount: Int?, error: String?) {
            lock.withLock {
                let err = (!done && error == nil) ? "Timed out waiting for ScreenCaptureKit capture" : error
                return (image, winCount, err)
            }
        }
    }

    static func captureViaScreenCaptureKit() -> (image: CGImage?, overlayWindowsVisible: Int?, error: String?) {
        let box = CaptureBox()
        let myPID = ProcessInfo.processInfo.processIdentifier

        Task.detached {
            var img: CGImage?
            var winCount: Int?
            var err: String?
            do {
                let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
                let ownWindows = content.windows.filter { $0.owningApplication?.processID == myPID }
                winCount = ownWindows.count

                if let display = content.displays.first {
                    let filter = SCContentFilter(display: display, excludingWindows: [])
                    let cfg = SCStreamConfiguration()
                    cfg.width = display.width
                    cfg.height = display.height
                    cfg.showsCursor = false
                    img = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: cfg)
                } else {
                    err = "No SCDisplay available"
                }
            } catch {
                err = error.localizedDescription
            }
            box.complete(image: img, winCount: winCount, error: err)
        }

        let deadline = Date().addingTimeInterval(10.0)
        while Date() < deadline {
            if box.isDone() { break }
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.03))
        }

        let snap = box.snapshot()
        return (snap.image, snap.winCount, snap.error)
    }

    static func countVisibleOwnWindowsInCGWindowList() -> Int {
        let myPID = ProcessInfo.processInfo.processIdentifier
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] else {
            return -1
        }
        var count = 0
        for item in list {
            if let pid = item[kCGWindowOwnerPID as String] as? Int32, pid == myPID {
                if let sharing = item[kCGWindowSharingState as String] as? Int, sharing != 0 {
                    count += 1
                }
            }
        }
        return count
    }

    /// Runs end-to-end FR-LD-08 check comparing baseline vs `.readOnly` vs `.none`.
    func verify(
        panelManager: OverlayPanelManager,
        artifactsDir: URL
    ) -> [CaptureDiffResult] {
        var results: [CaptureDiffResult] = []
        let origHidden = panelManager.isHiddenFromScreenShare

        // Step 1: Capture clean baseline (clear transparent frame, hidden).
        panelManager.enterSilentIdle()
        RunLoop.main.run(until: Date().addingTimeInterval(0.35))

        let baselineCLIURL = artifactsDir.appendingPathComponent("01_desktop_baseline.png")
        let baselineCLI = Self.captureViaScreencaptureCLI(outputURL: baselineCLIURL)
        let baselineSCK = Self.captureViaScreenCaptureKit()

        // Step 2: Visible control (`sharingType = .readOnly`) with bright G1 Pulse frame.
        panelManager.setHideFromScreenShare(false)
        panelManager.updateSettings { s in
            s.style = .g1Pulse
            s.palette = .lyrelight
            s.intensity = 1.25
        }
        panelManager.renderSingleFrameNow(forceNonSilent: true)
        RunLoop.main.run(until: Date().addingTimeInterval(0.45))

        let visibleCGCount = Self.countVisibleOwnWindowsInCGWindowList()
        let visibleCLIURL = artifactsDir.appendingPathComponent("fr_ld_08_control_visible_cli.png")
        let visibleCLI = Self.captureViaScreencaptureCLI(outputURL: visibleCLIURL)
        let visibleSCK = Self.captureViaScreenCaptureKit()
        if let sckImg = visibleSCK.image {
            Self.savePNG(sckImg, to: artifactsDir.appendingPathComponent("fr_ld_08_control_visible_sck.png"))
        }

        // Step 3: FR-LD-08 Protected (`sharingType = .none`) with same bright G1 Pulse frame.
        panelManager.setHideFromScreenShare(true)
        panelManager.renderSingleFrameNow(forceNonSilent: true)
        RunLoop.main.run(until: Date().addingTimeInterval(0.45))

        let hiddenCGCount = Self.countVisibleOwnWindowsInCGWindowList()
        let hiddenCLIURL = artifactsDir.appendingPathComponent("05_fr_ld_08_hidden_cli.png")
        let hiddenCLI = Self.captureViaScreencaptureCLI(outputURL: hiddenCLIURL)
        let hiddenSCK = Self.captureViaScreenCaptureKit()
        if let sckImg = hiddenSCK.image {
            Self.savePNG(sckImg, to: artifactsDir.appendingPathComponent("05_fr_ld_08_hidden_sck.png"))
        }

        // Evaluate ScreenCaptureKit (primary modern macOS screen-sharing API).
        if let baseImg = baselineSCK.image, let visImg = visibleSCK.image, let hidImg = hiddenSCK.image {
            let visDiff = Self.edgeMeanAbsDiff(baseline: baseImg, candidate: visImg)
            let hidDiff = Self.edgeMeanAbsDiff(baseline: baseImg, candidate: hidImg)
            let passed = (visDiff > 4.0) && (hidDiff < 1.5)
            let note = "SCK ownWindows(visible)=\(visibleSCK.overlayWindowsVisible ?? -1) ownWindows(hidden)=\(hiddenSCK.overlayWindowsVisible ?? -1)"
            logger.log("fr_ld_08_sck visDiff=\(String(format: "%.2f", visDiff)) hidDiff=\(String(format: "%.2f", hidDiff)) passed=\(passed) \(note)")
            results.append(CaptureDiffResult(
                method: "ScreenCaptureKit (SCScreenshotManager)",
                visibleControlEdgeDiff: visDiff,
                hiddenProtectedEdgeDiff: hidDiff,
                hiddenWindowCountInWindowList: hiddenCGCount,
                visibleWindowCountInWindowList: visibleCGCount,
                passed: passed,
                note: note
            ))
        } else {
            let err = hiddenSCK.error ?? visibleSCK.error ?? baselineSCK.error ?? "capture unavailable"
            logger.log("fr_ld_08_sck unavailable error=\(err)")
            results.append(CaptureDiffResult(
                method: "ScreenCaptureKit (SCScreenshotManager)",
                visibleControlEdgeDiff: -1,
                hiddenProtectedEdgeDiff: -1,
                hiddenWindowCountInWindowList: hiddenCGCount,
                visibleWindowCountInWindowList: visibleCGCount,
                passed: false,
                note: "Error: \(err)"
            ))
        }

        // Evaluate screencapture CLI.
        if let baseImg = baselineCLI, let visImg = visibleCLI, let hidImg = hiddenCLI {
            let visDiff = Self.edgeMeanAbsDiff(baseline: baseImg, candidate: visImg)
            let hidDiff = Self.edgeMeanAbsDiff(baseline: baseImg, candidate: hidImg)
            let passed = (visDiff > 4.0) && (hidDiff < 1.5)
            let note = "CGWindowList sharing!=none count: visible=\(visibleCGCount), hidden=\(hiddenCGCount)"
            logger.log("fr_ld_08_cli visDiff=\(String(format: "%.2f", visDiff)) hidDiff=\(String(format: "%.2f", hidDiff)) passed=\(passed) \(note)")
            results.append(CaptureDiffResult(
                method: "screencapture CLI",
                visibleControlEdgeDiff: visDiff,
                hiddenProtectedEdgeDiff: hidDiff,
                hiddenWindowCountInWindowList: hiddenCGCount,
                visibleWindowCountInWindowList: visibleCGCount,
                passed: passed,
                note: note
            ))
        }

        panelManager.setHideFromScreenShare(origHidden)
        return results
    }
}
