import AppKit
import Metal
import QuartzCore

struct GlowUniforms {
    var viewportAndTime: SIMD4<Float>
    var audioAndShape: SIMD4<Float>
    var notchParams: SIMD4<Float>
    var modeParams: SIMD4<Float>
    var colorA: SIMD4<Float>
    var colorB: SIMD4<Float>
}

final class SharedGlowMetal: @unchecked Sendable {
    let device: MTLDevice
    let commandQueue: MTLCommandQueue
    let pipeline: MTLRenderPipelineState

    init() throws {
        guard let device = MTLCreateSystemDefaultDevice(),
              let queue = device.makeCommandQueue() else {
            throw NSError(domain: "app.lyrelight.glow", code: 1)
        }
        let library: MTLLibrary
        if let lib = device.makeDefaultLibrary() {
            library = lib
        } else if let url = Bundle.main.url(forResource: "GlowShaders", withExtension: "metal"),
                  let source = try? String(contentsOf: url, encoding: .utf8) {
            library = try device.makeLibrary(source: source, options: nil)
        } else {
            throw NSError(domain: "app.lyrelight.glow", code: 2)
        }
        guard let vertex = library.makeFunction(name: "vertexBorderFrame"),
              let fragment = library.makeFunction(name: "fragmentGlow") else {
            throw NSError(domain: "app.lyrelight.glow", code: 3)
        }
        let desc = MTLRenderPipelineDescriptor()
        desc.vertexFunction = vertex
        desc.fragmentFunction = fragment
        desc.colorAttachments[0].pixelFormat = .bgra8Unorm
        desc.colorAttachments[0].isBlendingEnabled = false
        self.device = device
        self.commandQueue = queue
        self.pipeline = try device.makeRenderPipelineState(descriptor: desc)
    }
}

final class GlowMetalView: NSView {
    private let metal: SharedGlowMetal
    private var metalLayer: CAMetalLayer!
    private var displayLink: CADisplayLink?
    private let startTime = CACurrentMediaTime()
    var frameState = GlowDrawState()
    var applyMockedNotch = false

    var isDisplayLinkRunning: Bool { displayLink != nil }

    init(frame: NSRect, metal: SharedGlowMetal) {
        self.metal = metal
        super.init(frame: frame)
        wantsLayer = true
        layerContentsRedrawPolicy = .never
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func makeBackingLayer() -> CALayer {
        let layer = CAMetalLayer()
        layer.device = metal.device
        layer.pixelFormat = .bgra8Unorm
        layer.framebufferOnly = true
        layer.isOpaque = false
        layer.backgroundColor = NSColor.clear.cgColor
        layer.presentsWithTransaction = false
        layer.maximumDrawableCount = 3
        metalLayer = layer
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
        let scale = window?.backingScaleFactor ?? 2.0
        metalLayer.contentsScale = scale
        metalLayer.drawableSize = CGSize(
            width: max(1, bounds.width * scale),
            height: max(1, bounds.height * scale)
        )
    }

    func startRendering() {
        guard displayLink == nil else { return }
        let link = displayLink(target: self, selector: #selector(handleDisplayLink(_:)))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 30, maximum: 60, preferred: 60)
        link.add(to: .main, forMode: .common)
        displayLink = link
    }

    func enterSilentIdle() {
        displayLink?.invalidate()
        displayLink = nil
        renderClearFrame()
    }

    func stopCompletely() {
        displayLink?.invalidate()
        displayLink = nil
    }

    @objc private func handleDisplayLink(_ link: CADisplayLink) {
        renderFrame()
    }

    private func renderClearFrame() {
        guard let metalLayer,
              let drawable = metalLayer.nextDrawable(),
              let commandBuffer = metal.commandQueue.makeCommandBuffer() else { return }
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = drawable.texture
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        pass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
        commandBuffer.makeRenderCommandEncoder(descriptor: pass)?.endEncoding()
        commandBuffer.present(drawable)
        commandBuffer.commit()
    }

    private func renderFrame() {
        guard let metalLayer,
              let drawable = metalLayer.nextDrawable(),
              let commandBuffer = metal.commandQueue.makeCommandBuffer() else { return }
        let elapsed = Float(CACurrentMediaTime() - startTime)
        let notchW = applyMockedNotch
            ? mockedNotchWidth(screenWidth: Float(bounds.width), screenHeight: Float(bounds.height))
            : 0
        let notchH = applyMockedNotch
            ? mockedNotchHeight(screenWidth: Float(bounds.width), screenHeight: Float(bounds.height))
            : 0
        var uniforms = GlowUniforms(
            viewportAndTime: SIMD4(Float(bounds.width), Float(bounds.height), Float(metalLayer.contentsScale), elapsed),
            audioAndShape: SIMD4(frameState.beat, frameState.loudness, frameState.intensity, 10),
            notchParams: SIMD4(notchW, notchH, 10, 10),
            modeParams: SIMD4(
                frameState.shaderId,
                frameState.singleColor ? 1 : 0,
                frameState.thickness,
                168 * frameState.thickness
            ),
            colorA: SIMD4(frameState.colorA.0, frameState.colorA.1, frameState.colorA.2, 1),
            colorB: SIMD4(frameState.colorB.0, frameState.colorB.1, frameState.colorB.2, 1)
        )
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = drawable.texture
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        pass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
        guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: pass) else { return }
        encoder.setRenderPipelineState(metal.pipeline)
        encoder.setVertexBytes(&uniforms, length: MemoryLayout<GlowUniforms>.stride, index: 0)
        encoder.setFragmentBytes(&uniforms, length: MemoryLayout<GlowUniforms>.stride, index: 0)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 24)
        encoder.endEncoding()
        commandBuffer.present(drawable)
        commandBuffer.commit()
    }
}

struct GlowDrawState {
    var beat: Float = 0
    var loudness: Float = 0
    var intensity: Float = 1
    var thickness: Float = 1
    var shaderId: Float = 0
    var singleColor = false
    var colorA: (Float, Float, Float) = (0.42, 0.62, 0.98)
    var colorB: (Float, Float, Float) = (0.92, 0.48, 0.78)
}
