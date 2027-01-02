import AppKit
import Foundation

/// DSP consumer. PCM stays on the C ABI ring; only envelope crosses to the shell.
final class GlowAudioPipeline: @unchecked Sendable {
    private let ring: OpaquePointer
    private var dsp: OpaquePointer?
    private var tap: ProcessTapSession?
    private var thread: Thread?
    private var running = false
    private let lock = NSLock()
    private var latest = LyrelightDspFrame()
    var onPermission: ((SystemAudioPermission) -> Void)?

    init() {
        ring = lyrelight_rb_new(8192)
    }

    deinit {
        stop()
        lyrelight_rb_free(ring)
    }

    func start() throws {
        lock.lock()
        let already = running
        lock.unlock()
        if already { return }
        let engine = lyrelight_dsp_new(48_000)
        lock.lock()
        dsp = engine
        lock.unlock()
        let session = ProcessTapSession(ring: ring)
        session.onPermissionAllowed = { [weak self] in
            self?.onPermission?(.allowed)
        }
        session.onTapFailed = { [weak self] status in
            self?.onPermission?(SystemAudioPermissionProbe.permission(fromTapStatus: status, started: false))
        }
        session.onSampleRateChanged = { [weak self] rate in
            guard let self else { return }
            self.lock.lock()
            if let dsp = self.dsp {
                lyrelight_dsp_free(dsp)
            }
            self.dsp = lyrelight_dsp_new(UInt32(rate.rounded()))
            self.lock.unlock()
        }
        do {
            try session.start()
        } catch {
            lock.lock()
            if let dsp {
                lyrelight_dsp_free(dsp)
                self.dsp = nil
            }
            lock.unlock()
            throw error
        }
        tap = session
        lock.lock()
        running = true
        lock.unlock()
        let thread = Thread { [weak self] in
            self?.consumeLoop()
        }
        thread.name = "app.lyrelight.glow-dsp"
        thread.qualityOfService = .userInteractive
        self.thread = thread
        thread.start()
    }

    func stop() {
        lock.lock()
        running = false
        lock.unlock()
        tap?.stop()
        tap = nil
        thread = nil
        lock.lock()
        if let dsp {
            lyrelight_dsp_free(dsp)
            self.dsp = nil
        }
        latest = LyrelightDspFrame()
        lock.unlock()
    }

    func setAttackRelease(attackMs: Float, releaseMs: Float) {
        lock.lock()
        if let dsp {
            lyrelight_dsp_set_attack_release(dsp, attackMs, releaseMs)
        }
        lock.unlock()
    }

    func snapshot() -> LyrelightDspFrame {
        lock.lock()
        defer { lock.unlock() }
        return latest
    }

    var isRunning: Bool {
        lock.lock()
        defer { lock.unlock() }
        return running
    }

    private func consumeLoop() {
        while true {
            lock.lock()
            let keepGoing = running
            lock.unlock()
            if !keepGoing { break }
            lock.lock()
            if let dsp {
                var frame = LyrelightDspFrame()
                var ts: UInt64 = 0
                let hops = lyrelight_dsp_drain_rb(dsp, ring, &frame, &ts)
                if hops > 0 {
                    latest = frame
                }
            }
            lock.unlock()
            usleep(1_000)
        }
    }
}

enum ArtworkPalette {
    static func rgbPixels(from image: NSImage?) -> [UInt8] {
        guard let image else { return [] }
        let size = NSSize(width: 32, height: 32)
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: 32,
            pixelsHigh: 32,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 32 * 4,
            bitsPerPixel: 32
        ) else { return [] }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        image.draw(in: NSRect(origin: .zero, size: size))
        NSGraphicsContext.restoreGraphicsState()
        guard let data = rep.bitmapData else { return [] }
        var rgb: [UInt8] = []
        rgb.reserveCapacity(32 * 32 * 3)
        for i in 0..<(32 * 32) {
            rgb.append(data[i * 4])
            rgb.append(data[i * 4 + 1])
            rgb.append(data[i * 4 + 2])
        }
        return rgb
    }
}
