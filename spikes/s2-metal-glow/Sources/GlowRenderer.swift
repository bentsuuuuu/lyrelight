import AppKit
import Darwin
import Foundation
import Metal
import QuartzCore

/// Must stay 16-byte aligned and match `GlowUniforms` in GlowShaders.metal identically.
struct GlowUniforms {
    var viewportAndTime: SIMD4<Float>
    var audioAndShape: SIMD4<Float>
    var notchParams: SIMD4<Float>
    var modeParams: SIMD4<Float>
    var colorA: SIMD4<Float>
    var colorB: SIMD4<Float>
    var colorC: SIMD4<Float>
}

struct NotchGeometry {
    let width: CGFloat
    let height: CGFloat
    let cornerRadius: CGFloat
    let fillet: CGFloat

    static let none = NotchGeometry(width: 0, height: 0, cornerRadius: 0, fillet: 0)

    static func mocked(for screenSize: CGSize) -> NotchGeometry {
        // Realistic MacBook Pro / M2 Air notch dimensions, scaled gently on smaller displays.
        let width = min(204.0, max(150.0, screenSize.width * 0.135))
        let height: CGFloat = screenSize.height >= 900 ? 36.0 : 32.0
        return NotchGeometry(width: width, height: height, cornerRadius: 10.0, fillet: 10.0)
    }

    static func fromScreen(_ screen: NSScreen) -> NotchGeometry {
        let topInset = screen.safeAreaInsets.top
        guard topInset > 1.0 else {
            return .none
        }
        let width: CGFloat
        if let left = screen.auxiliaryTopLeftArea, let right = screen.auxiliaryTopRightArea {
            width = max(0.0, right.minX - left.maxX)
        } else {
            width = 200.0
        }
        guard width > 10.0 else {
            return .none
        }
        return NotchGeometry(width: width, height: topInset, cornerRadius: 10.0, fillet: 10.0)
    }
}

final class FrameTelemetry {
    private let lock = NSLock()
    private(set) var callbacksFired: Int = 0
    private(set) var commandBuffersSubmitted: Int = 0
    private(set) var drawableTimeouts: Int = 0
    private(set) var framesSkipped: Int = 0
    private(set) var cpuEncodeSamplesMs: [Double] = []
    private(set) var gpuExecSamplesMs: [Double] = []
    private(set) var frameIntervalSamplesMs: [Double] = []
    private var lastFrameTimestamp: CFTimeInterval = 0

    func reset() {
        lock.lock()
        defer { lock.unlock() }
        callbacksFired = 0
        commandBuffersSubmitted = 0
        drawableTimeouts = 0
        framesSkipped = 0
        cpuEncodeSamplesMs.removeAll(keepingCapacity: true)
        gpuExecSamplesMs.removeAll(keepingCapacity: true)
        frameIntervalSamplesMs.removeAll(keepingCapacity: true)
        lastFrameTimestamp = 0
    }

    func recordCallback(now: CFTimeInterval) {
        lock.lock()
        defer { lock.unlock() }
        callbacksFired += 1
        if lastFrameTimestamp > 0 {
            let dtMs = (now - lastFrameTimestamp) * 1000.0
            if dtMs > 0 && dtMs < 5000 {
                frameIntervalSamplesMs.append(dtMs)
            }
        }
        lastFrameTimestamp = now
    }

    func recordDrawableTimeout() {
        lock.lock()
        defer { lock.unlock() }
        drawableTimeouts += 1
    }

    func recordSkip() {
        lock.lock()
        defer { lock.unlock() }
        framesSkipped += 1
    }

    func recordEncode(cpuMs: Double) {
        lock.lock()
        defer { lock.unlock() }
        commandBuffersSubmitted += 1
        cpuEncodeSamplesMs.append(cpuMs)
    }

    func recordGpu(gpuMs: Double) {
        guard gpuMs > 0, gpuMs.isFinite else { return }
        lock.lock()
        defer { lock.unlock() }
        gpuExecSamplesMs.append(gpuMs)
    }

    struct Snapshot {
        let callbacksFired: Int
        let commandBuffersSubmitted: Int
        let drawableTimeouts: Int
        let framesSkipped: Int
        let cpuEncodeSamplesMs: [Double]
        let gpuExecSamplesMs: [Double]
        let frameIntervalSamplesMs: [Double]
    }

    func snapshot() -> Snapshot {
        lock.lock()
        defer { lock.unlock() }
        return Snapshot(
            callbacksFired: callbacksFired,
            commandBuffersSubmitted: commandBuffersSubmitted,
            drawableTimeouts: drawableTimeouts,
            framesSkipped: framesSkipped,
            cpuEncodeSamplesMs: cpuEncodeSamplesMs,
            gpuExecSamplesMs: gpuExecSamplesMs,
            frameIntervalSamplesMs: frameIntervalSamplesMs
        )
    }
}

final class SharedMetalContext {
    let device: MTLDevice
    let commandQueue: MTLCommandQueue
    let borderFramePipeline: MTLRenderPipelineState
    let fullscreenPipeline: MTLRenderPipelineState

    init(metallibURL: URL?, metalSourceURL: URL?) throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw NSError(domain: "GlowMetal", code: 1, userInfo: [NSLocalizedDescriptionKey: "MTLCreateSystemDefaultDevice() returned nil"])
        }
        guard let queue = device.makeCommandQueue() else {
            throw NSError(domain: "GlowMetal", code: 2, userInfo: [NSLocalizedDescriptionKey: "Failed to create MTLCommandQueue"])
        }

        let library: MTLLibrary
        if let metallibURL, FileManager.default.fileExists(atPath: metallibURL.path) {
            library = try device.makeLibrary(URL: metallibURL)
        } else if let metalSourceURL, FileManager.default.fileExists(atPath: metalSourceURL.path) {
            let source = try String(contentsOf: metalSourceURL, encoding: .utf8)
            library = try device.makeLibrary(source: source, options: nil)
        } else {
            throw NSError(domain: "GlowMetal", code: 3, userInfo: [NSLocalizedDescriptionKey: "Neither GlowShaders.metallib nor GlowShaders.metal found"])
        }

        guard let fragFn = library.makeFunction(name: "fragmentGlow"),
              let borderVertFn = library.makeFunction(name: "vertexBorderFrame"),
              let fullVertFn = library.makeFunction(name: "vertexFullscreen") else {
            throw NSError(domain: "GlowMetal", code: 4, userInfo: [NSLocalizedDescriptionKey: "Missing Metal shader entry points"])
        }

        func makePipeline(vertexFn: MTLFunction) throws -> MTLRenderPipelineState {
            let desc = MTLRenderPipelineDescriptor()
            desc.vertexFunction = vertexFn
            desc.fragmentFunction = fragFn
            desc.colorAttachments[0].pixelFormat = .bgra8Unorm
            // Shader outputs premultiplied alpha directly onto cleared transparent drawable.
            desc.colorAttachments[0].isBlendingEnabled = false
            return try device.makeRenderPipelineState(descriptor: desc)
        }

        self.device = device
        self.commandQueue = queue
        self.borderFramePipeline = try makePipeline(vertexFn: borderVertFn)
        self.fullscreenPipeline = try makePipeline(vertexFn: fullVertFn)
    }
}

struct RenderSettings {
    var style: GlowStyle
    var palette: ColorPalette
    var notchMode: NotchMode
    var showNotchPill: Bool
    var geometry: GeometryMode
    var renderScale: CGFloat
    var targetFPS: Int
    var intensity: Float
    var thicknessScale: Float
    var driver: FrameDriver
    var leanEncode: Bool
    var skipEpsilon: Float
}

/// The AppKit-derived state a frame needs, captured on the main thread so frames can be
/// encoded on any thread without touching `NSView` or `NSScreen`.
struct FrameInputs {
    var widthPt: Float
    var heightPt: Float
    var contentsScale: Float
    var notch: NotchGeometry
    var cornerRadius: Float
    var settings: RenderSettings
}

enum TickResult {
    case rendered
    case skipped
    case silent
    case paused
    case noDrawable
}

/// A long-lived thread with its own run loop, used to schedule `CAMetalDisplayLink`s off the main thread.
final class RenderThread: NSObject {
    static let shared = RenderThread()

    private(set) var runLoop: RunLoop!
    private var cfRunLoop: CFRunLoop!
    private let ready = DispatchSemaphore(value: 0)

    private override init() {
        super.init()
        let thread = Thread { [unowned self] in
            self.runLoop = RunLoop.current
            self.cfRunLoop = CFRunLoopGetCurrent()
            RunLoop.current.add(NSMachPort(), forMode: .default)
            self.ready.signal()
            while true {
                autoreleasepool {
                    _ = RunLoop.current.run(mode: .default, before: .distantFuture)
                }
            }
        }
        thread.name = "lyrelight.glow.render"
        thread.qualityOfService = .userInteractive
        thread.start()
        ready.wait()
    }

    /// Runs `block` on the render thread and waits for it. The render thread never waits on
    /// the main thread (silence is reported with `DispatchQueue.main.async`), so this cannot deadlock.
    func performAndWait(_ block: @escaping () -> Void) {
        if CFRunLoopGetCurrent() === cfRunLoop {
            block()
            return
        }
        let done = DispatchSemaphore(value: 0)
        CFRunLoopPerformBlock(cfRunLoop, CFRunLoopMode.defaultMode.rawValue) {
            block()
            done.signal()
        }
        CFRunLoopWakeUp(cfRunLoop)
        done.wait()
    }
}

/// One timer that ticks every display's renderer on a background queue. It is not locked to
/// vsync, so at most one wakeup per frame is paid regardless of the number of displays.
final class SharedFrameTimer {
    private let queue = DispatchQueue(label: "lyrelight.glow.shared-timer", qos: .userInteractive)
    private var timer: DispatchSourceTimer?

    var isRunning: Bool { timer != nil }

    func start(fps: Int, tick: @escaping (CFTimeInterval) -> Void) {
        stop()
        let source = DispatchSource.makeTimerSource(queue: queue)
        let intervalNs = Int(1_000_000_000.0 / Double(max(1, fps)))
        source.schedule(deadline: .now(), repeating: .nanoseconds(intervalNs), leeway: .milliseconds(2))
        source.setEventHandler {
            tick(CACurrentMediaTime())
        }
        source.resume()
        timer = source
    }

    /// Returns only after any in-flight tick has finished, so the caller may render on the main thread next.
    func stop() {
        guard let source = timer else { return }
        timer = nil
        source.cancel()
        queue.sync {}
    }
}

/// Per-display Metal renderer. It may be ticked from the main thread (`CADisplayLink`), the render
/// thread (`CAMetalDisplayLink`) or the shared timer queue, but only from one of them at a time:
/// every driver is stopped synchronously before another thread renders.
final class GlowFrameRenderer: NSObject, CAMetalDisplayLinkDelegate {
    let metalLayer: CAMetalLayer
    private let metalContext: SharedMetalContext
    private let envelopeGenerator: FakeEnvelopeGenerator
    private let telemetry: FrameTelemetry
    private let startTime: CFTimeInterval

    private let stateLock = NSLock()
    private var inputs: FrameInputs
    private var paused = true
    private var metalLinkActive = false

    private var metalLink: CAMetalDisplayLink?
    private let reusablePass = MTLRenderPassDescriptor()
    private var lastBeat: Float = -1
    private var lastLoudness: Float = -1
    private var lastRenderTime: CFTimeInterval = 0
    private var frameCounter = 0

    /// Called on the main thread when a tick sees silence.
    var onSilence: (() -> Void)?

    /// A skipped frame never holds the glow longer than this, so the slow colour drift keeps moving.
    private static let maxSkipInterval: CFTimeInterval = 0.25
    private static let leanGpuSampleEvery = 8

    init(
        metalLayer: CAMetalLayer,
        metalContext: SharedMetalContext,
        envelopeGenerator: FakeEnvelopeGenerator,
        telemetry: FrameTelemetry,
        inputs: FrameInputs,
        startTime: CFTimeInterval
    ) {
        self.metalLayer = metalLayer
        self.metalContext = metalContext
        self.envelopeGenerator = envelopeGenerator
        self.telemetry = telemetry
        self.inputs = inputs
        self.startTime = startTime
        super.init()
        reusablePass.colorAttachments[0].loadAction = .clear
        reusablePass.colorAttachments[0].storeAction = .store
        reusablePass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
    }

    static func frameRateRange(fps: Int) -> CAFrameRateRange {
        let f = Float(fps)
        return CAFrameRateRange(minimum: min(f, 30), maximum: f, preferred: f)
    }

    func updateInputs(_ newInputs: FrameInputs) {
        stateLock.withLock { inputs = newInputs }
    }

    func setPaused(_ value: Bool) {
        stateLock.withLock { paused = value }
    }

    var isMetalLinkActive: Bool {
        stateLock.withLock { metalLinkActive }
    }

    func startMetalLink(fps: Int) {
        stateLock.withLock { metalLinkActive = true }
        RenderThread.shared.performAndWait { [self] in
            if let link = metalLink {
                link.preferredFrameRateRange = Self.frameRateRange(fps: fps)
                return
            }
            let link = CAMetalDisplayLink(metalLayer: metalLayer)
            link.delegate = self
            link.preferredFrameRateRange = Self.frameRateRange(fps: fps)
            link.add(to: RenderThread.shared.runLoop, forMode: .default)
            metalLink = link
        }
    }

    func updateMetalLinkFrameRate(fps: Int) {
        RenderThread.shared.performAndWait { [self] in
            metalLink?.preferredFrameRateRange = Self.frameRateRange(fps: fps)
        }
    }

    func stopMetalLink() {
        RenderThread.shared.performAndWait { [self] in
            metalLink?.invalidate()
            metalLink = nil
        }
        stateLock.withLock { metalLinkActive = false }
    }

    func metalDisplayLink(_ link: CAMetalDisplayLink, needsUpdate update: CAMetalDisplayLink.Update) {
        tick(now: CACurrentMediaTime(), providedDrawable: update.drawable)
    }

    @discardableResult
    func tick(now: CFTimeInterval, providedDrawable: CAMetalDrawable? = nil) -> TickResult {
        let (frameInputs, isPaused) = stateLock.withLock { (inputs, paused) }
        if isPaused {
            telemetry.recordCallback(now: now)
            return .paused
        }
        let elapsed = now - startTime
        let sample = envelopeGenerator.sample(at: elapsed)
        if sample.isSilent {
            setPaused(true)
            let handler = onSilence
            DispatchQueue.main.async { handler?() }
            return .silent
        }

        telemetry.recordCallback(now: now)

        let eps = frameInputs.settings.skipEpsilon
        if eps > 0, lastRenderTime > 0,
           abs(sample.beatEnvelope - lastBeat) < eps,
           abs(sample.loudness - lastLoudness) < eps,
           now - lastRenderTime < Self.maxSkipInterval {
            telemetry.recordSkip()
            return .skipped
        }

        let presented = encodeAndPresent(
            sample: sample,
            elapsed: elapsed,
            inputs: frameInputs,
            providedDrawable: providedDrawable,
            countInTelemetry: true
        )
        guard presented else { return .noDrawable }
        lastBeat = sample.beatEnvelope
        lastLoudness = sample.loudness
        lastRenderTime = now
        return .rendered
    }

    func renderSingleFrame(forceNonSilent: Bool) {
        let frameInputs = stateLock.withLock { inputs }
        let elapsed = CACurrentMediaTime() - startTime
        let sample = forceNonSilent
            ? AudioEnvelopeSample(beatEnvelope: 0.85, loudness: 0.88, isSilent: false)
            : envelopeGenerator.sample(at: elapsed)
        _ = encodeAndPresent(
            sample: sample,
            elapsed: elapsed,
            inputs: frameInputs,
            providedDrawable: nil,
            countInTelemetry: false
        )
    }

    func renderClearFrame() {
        guard let drawable = metalLayer.nextDrawable(),
              let commandBuffer = metalContext.commandQueue.makeCommandBuffer() else {
            return
        }
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = drawable.texture
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        pass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
        if let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: pass) {
            encoder.endEncoding()
        }
        commandBuffer.present(drawable)
        commandBuffer.commit()
        lastRenderTime = 0
    }

    private func encodeAndPresent(
        sample: AudioEnvelopeSample,
        elapsed: CFTimeInterval,
        inputs: FrameInputs,
        providedDrawable: CAMetalDrawable?,
        countInTelemetry: Bool
    ) -> Bool {
        let encodeStart = CACurrentMediaTime()
        let settings = inputs.settings
        let lean = settings.leanEncode

        guard let drawable = providedDrawable ?? metalLayer.nextDrawable() else {
            if countInTelemetry {
                telemetry.recordDrawableTimeout()
            }
            return false
        }
        guard let commandBuffer = metalContext.commandQueue.makeCommandBuffer() else {
            return false
        }

        let paletteColors = settings.palette.colors
        let marginPts: Float = (settings.style == .g8Aurora ? 184.0 : 168.0) * settings.thicknessScale

        var uniforms = GlowUniforms(
            viewportAndTime: SIMD4<Float>(inputs.widthPt, inputs.heightPt, inputs.contentsScale, Float(elapsed)),
            audioAndShape: SIMD4<Float>(sample.beatEnvelope, sample.loudness, settings.intensity, inputs.cornerRadius),
            notchParams: SIMD4<Float>(
                Float(inputs.notch.width),
                Float(inputs.notch.height),
                Float(inputs.notch.cornerRadius),
                Float(inputs.notch.fillet)
            ),
            modeParams: SIMD4<Float>(
                settings.style.shaderId,
                (settings.showNotchPill && settings.notchMode == .mock) ? 1.0 : 0.0,
                settings.thicknessScale,
                marginPts
            ),
            colorA: paletteColors.0,
            colorB: paletteColors.1,
            colorC: paletteColors.2
        )

        let pass: MTLRenderPassDescriptor
        if lean {
            pass = reusablePass
        } else {
            pass = MTLRenderPassDescriptor()
            pass.colorAttachments[0].loadAction = .clear
            pass.colorAttachments[0].storeAction = .store
            pass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
        }
        pass.colorAttachments[0].texture = drawable.texture
        let maybeEncoder = commandBuffer.makeRenderCommandEncoder(descriptor: pass)
        // The reused descriptor must not keep the drawable's texture alive between frames.
        pass.colorAttachments[0].texture = nil
        guard let encoder = maybeEncoder else {
            return false
        }

        switch settings.geometry {
        case .borderFrame:
            encoder.setRenderPipelineState(metalContext.borderFramePipeline)
            encoder.setVertexBytes(&uniforms, length: MemoryLayout<GlowUniforms>.stride, index: 0)
            encoder.setFragmentBytes(&uniforms, length: MemoryLayout<GlowUniforms>.stride, index: 0)
            encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 24)
        case .fullscreen:
            encoder.setRenderPipelineState(metalContext.fullscreenPipeline)
            encoder.setFragmentBytes(&uniforms, length: MemoryLayout<GlowUniforms>.stride, index: 0)
            encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        }
        encoder.endEncoding()

        frameCounter &+= 1
        // Each completed handler wakes a Metal callback thread, so lean mode only samples GPU time.
        let sampleGpu = countInTelemetry && (!lean || frameCounter % Self.leanGpuSampleEvery == 0)
        if sampleGpu {
            let telemetryRef = telemetry
            commandBuffer.addCompletedHandler { cb in
                if cb.gpuEndTime > cb.gpuStartTime && cb.gpuStartTime > 0 {
                    telemetryRef.recordGpu(gpuMs: (cb.gpuEndTime - cb.gpuStartTime) * 1000.0)
                }
            }
        }

        commandBuffer.present(drawable)
        commandBuffer.commit()

        if countInTelemetry {
            telemetry.recordEncode(cpuMs: (CACurrentMediaTime() - encodeStart) * 1000.0)
        }
        return true
    }
}

/// Layer-backed `CAMetalLayer` host for one display. Main-thread only: it captures AppKit state into
/// `FrameInputs` and starts or stops the frame driver the settings pick. When silent it renders one
/// transparent clear frame and stops the driver, so zero frame callbacks run (PF-03).
final class MetalGlowView: NSView {
    private let metalContext: SharedMetalContext
    private let envelopeGenerator: FakeEnvelopeGenerator
    let telemetry: FrameTelemetry
    let displayLabel: String

    private var metalLayer: CAMetalLayer!
    private(set) var renderer: GlowFrameRenderer!
    private var displayLink: CADisplayLink?
    private let startTime: CFTimeInterval = CACurrentMediaTime()

    var onSilence: (() -> Void)? {
        didSet { renderer?.onSilence = onSilence }
    }

    var settings: RenderSettings {
        didSet {
            if oldValue.renderScale != settings.renderScale {
                updateDrawableSize()
            }
            refreshInputs()
            if oldValue.targetFPS != settings.targetFPS {
                updateFrameRate()
            }
        }
    }

    /// True while this view's own display link or Metal display link is scheduled.
    var isDisplayLinkRunning: Bool {
        displayLink != nil || (renderer?.isMetalLinkActive ?? false)
    }

    init(
        frame: NSRect,
        metalContext: SharedMetalContext,
        envelopeGenerator: FakeEnvelopeGenerator,
        settings: RenderSettings,
        telemetry: FrameTelemetry,
        displayLabel: String
    ) {
        self.metalContext = metalContext
        self.envelopeGenerator = envelopeGenerator
        self.settings = settings
        self.telemetry = telemetry
        self.displayLabel = displayLabel
        super.init(frame: frame)

        wantsLayer = true
        layerContentsRedrawPolicy = .never
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func makeBackingLayer() -> CALayer {
        let layer = CAMetalLayer()
        layer.device = metalContext.device
        layer.pixelFormat = .bgra8Unorm
        layer.framebufferOnly = true
        layer.isOpaque = false
        layer.backgroundColor = NSColor.clear.cgColor
        layer.presentsWithTransaction = false
        layer.allowsNextDrawableTimeout = true
        layer.maximumDrawableCount = 3
        self.metalLayer = layer
        let renderer = GlowFrameRenderer(
            metalLayer: layer,
            metalContext: metalContext,
            envelopeGenerator: envelopeGenerator,
            telemetry: telemetry,
            inputs: makeInputs(),
            startTime: startTime
        )
        renderer.onSilence = onSilence
        self.renderer = renderer
        return layer
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateDrawableSize()
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        updateDrawableSize()
    }

    func updateDrawableSize() {
        guard let metalLayer else { return }
        let backingScale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
        let effectiveScale = max(0.5, backingScale * settings.renderScale)
        metalLayer.contentsScale = effectiveScale
        let widthPx = max(1, Int((bounds.width * effectiveScale).rounded()))
        let heightPx = max(1, Int((bounds.height * effectiveScale).rounded()))
        metalLayer.drawableSize = CGSize(width: widthPx, height: heightPx)
        refreshInputs()
    }

    func startRendering() {
        guard let renderer else { return }
        refreshInputs()
        renderer.setPaused(false)
        switch settings.driver {
        case .displayLink:
            if renderer.isMetalLinkActive { renderer.stopMetalLink() }
            guard displayLink == nil else { return }
            let link = self.displayLink(target: self, selector: #selector(handleDisplayLink(_:)))
            link.preferredFrameRateRange = GlowFrameRenderer.frameRateRange(fps: settings.targetFPS)
            link.add(to: .main, forMode: .common)
            displayLink = link
        case .metalLink:
            invalidateDisplayLink()
            renderer.startMetalLink(fps: settings.targetFPS)
            // The window server can skip a shadowless clear panel and never return the link's
            // drawables, which stalls it; committing a shadow for one run-loop turn wakes it up.
            if let window, !window.hasShadow {
                window.hasShadow = true
                DispatchQueue.main.async { window.hasShadow = false }
            }
        case .sharedTimer:
            invalidateDisplayLink()
            if renderer.isMetalLinkActive { renderer.stopMetalLink() }
        }
    }

    /// Stops every driver for this view, then clears the drawable to transparent.
    /// The shared timer must already be stopped by the panel manager.
    func enterSilentIdle() {
        stopCompletely()
        renderer?.renderClearFrame()
    }

    func stopCompletely() {
        guard let renderer else { return }
        renderer.setPaused(true)
        invalidateDisplayLink()
        if renderer.isMetalLinkActive { renderer.stopMetalLink() }
    }

    func renderSingleFrameNow(forceNonSilent: Bool = false) {
        refreshInputs()
        renderer?.renderSingleFrame(forceNonSilent: forceNonSilent)
    }

    private func invalidateDisplayLink() {
        displayLink?.invalidate()
        displayLink = nil
    }

    private func updateFrameRate() {
        displayLink?.preferredFrameRateRange = GlowFrameRenderer.frameRateRange(fps: settings.targetFPS)
        if let renderer, renderer.isMetalLinkActive {
            renderer.updateMetalLinkFrameRate(fps: settings.targetFPS)
        }
    }

    @objc private func handleDisplayLink(_ link: CADisplayLink) {
        if renderer.tick(now: CACurrentMediaTime()) == .paused {
            invalidateDisplayLink()
        }
    }

    private func refreshInputs() {
        guard let renderer else { return }
        renderer.updateInputs(makeInputs())
    }

    private func makeInputs() -> FrameInputs {
        let hasRealNotch = (window?.screen?.safeAreaInsets.top ?? 0) > 0
        return FrameInputs(
            widthPt: Float(bounds.width),
            heightPt: Float(bounds.height),
            contentsScale: Float(metalLayer?.contentsScale ?? 2.0),
            notch: currentNotchGeometry(),
            cornerRadius: (settings.notchMode == .mock || hasRealNotch) ? 14.0 : 8.0,
            settings: settings
        )
    }

    private func currentNotchGeometry() -> NotchGeometry {
        switch settings.notchMode {
        case .off:
            return .none
        case .mock:
            return .mocked(for: bounds.size)
        case .real:
            if let screen = window?.screen {
                return .fromScreen(screen)
            }
            return .none
        }
    }
}
