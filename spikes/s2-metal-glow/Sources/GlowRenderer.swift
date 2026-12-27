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
}

/// Layer-backed CAMetalLayer view driven by a per-display CADisplayLink.
/// When silent, renders one transparent clear frame and invalidates the display link
/// so literally zero callbacks run (PF-03).
final class MetalGlowView: NSView {
    private let metalContext: SharedMetalContext
    private let envelopeGenerator: FakeEnvelopeGenerator
    let telemetry: FrameTelemetry
    let displayLabel: String

    private var metalLayer: CAMetalLayer!
    private var displayLink: CADisplayLink?
    private var startTime: CFTimeInterval = CACurrentMediaTime()
    private var isSilentPaused: Bool = false

    var settings: RenderSettings {
        didSet {
            if oldValue.renderScale != settings.renderScale {
                updateDrawableSize()
            }
            if oldValue.targetFPS != settings.targetFPS {
                updateDisplayLinkFrameRate()
            }
        }
    }

    var isDisplayLinkRunning: Bool {
        displayLink != nil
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
    }

    func startRendering() {
        isSilentPaused = false
        guard displayLink == nil else { return }
        let link = self.displayLink(target: self, selector: #selector(handleDisplayLink(_:)))
        configureFrameRate(on: link)
        link.add(to: .main, forMode: .common)
        displayLink = link
    }

    /// Stops and invalidates the display link completely after clearing the drawable to transparent.
    /// Guarantees zero frame callbacks fire during silence (PF-03).
    func enterSilentIdle() {
        isSilentPaused = true
        if let link = displayLink {
            link.invalidate()
            displayLink = nil
        }
        renderClearFrame()
    }

    func stopCompletely() {
        isSilentPaused = true
        if let link = displayLink {
            link.invalidate()
            displayLink = nil
        }
    }

    func renderSingleFrameNow(forceNonSilent: Bool = false) {
        let now = CACurrentMediaTime()
        renderFrame(now: now, countInTelemetry: false, forceNonSilent: forceNonSilent)
    }

    private func updateDisplayLinkFrameRate() {
        if let link = displayLink {
            configureFrameRate(on: link)
        }
    }

    private func configureFrameRate(on link: CADisplayLink) {
        let fps = Float(settings.targetFPS)
        link.preferredFrameRateRange = CAFrameRateRange(minimum: min(fps, 30), maximum: fps, preferred: fps)
    }

    @objc private func handleDisplayLink(_ link: CADisplayLink) {
        if isSilentPaused {
            link.invalidate()
            displayLink = nil
            return
        }
        let now = CACurrentMediaTime()
        let elapsed = now - startTime
        let sample = envelopeGenerator.sample(at: elapsed)

        if sample.isSilent {
            enterSilentIdle()
            if envelopeGenerator.mode == .cycle {
                DispatchQueue.main.asyncAfter(deadline: .now() + 5.2) { [weak self] in
                    guard let self, self.envelopeGenerator.mode == .cycle else { return }
                    self.startRendering()
                }
            }
            return
        }

        telemetry.recordCallback(now: now)
        renderFrame(now: now, countInTelemetry: true, forceNonSilent: false)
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

    private func renderClearFrame() {
        guard let metalLayer,
              let drawable = metalLayer.nextDrawable(),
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
    }

    private func renderFrame(now: CFTimeInterval, countInTelemetry: Bool, forceNonSilent: Bool) {
        let encodeStart = CACurrentMediaTime()

        guard let metalLayer else { return }
        guard let drawable = metalLayer.nextDrawable() else {
            if countInTelemetry {
                telemetry.recordDrawableTimeout()
            }
            return
        }
        guard let commandBuffer = metalContext.commandQueue.makeCommandBuffer() else {
            return
        }

        let elapsed = now - startTime
        let sample: AudioEnvelopeSample
        if forceNonSilent {
            sample = AudioEnvelopeSample(beatEnvelope: 0.85, loudness: 0.88, isSilent: false)
        } else {
            sample = envelopeGenerator.sample(at: elapsed)
        }

        let notch = currentNotchGeometry()
        let cornerRadius: Float = (settings.notchMode == .mock || (window?.screen?.safeAreaInsets.top ?? 0) > 0) ? 14.0 : 8.0
        let paletteColors = settings.palette.colors
        let marginPts: Float = (settings.style == .g8Aurora ? 184.0 : 168.0) * settings.thicknessScale

        var uniforms = GlowUniforms(
            viewportAndTime: SIMD4<Float>(
                Float(bounds.width),
                Float(bounds.height),
                Float(metalLayer.contentsScale),
                Float(elapsed)
            ),
            audioAndShape: SIMD4<Float>(
                sample.beatEnvelope,
                sample.loudness,
                settings.intensity,
                cornerRadius
            ),
            notchParams: SIMD4<Float>(
                Float(notch.width),
                Float(notch.height),
                Float(notch.cornerRadius),
                Float(notch.fillet)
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

        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = drawable.texture
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        pass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)

        guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: pass) else {
            return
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

        if countInTelemetry {
            let telemetryRef = self.telemetry
            commandBuffer.addCompletedHandler { cb in
                if cb.gpuEndTime > cb.gpuStartTime && cb.gpuStartTime > 0 {
                    let gpuMs = (cb.gpuEndTime - cb.gpuStartTime) * 1000.0
                    telemetryRef.recordGpu(gpuMs: gpuMs)
                }
            }
        }

        commandBuffer.present(drawable)
        commandBuffer.commit()

        if countInTelemetry {
            let encodeMs = (CACurrentMediaTime() - encodeStart) * 1000.0
            telemetry.recordEncode(cpuMs: encodeMs)
        }
    }
}
