import AppKit
import CoreGraphics
import Foundation

/// Borderless, click-through, non-activating overlay panel that floats over
/// fullscreen apps and joins all Spaces without stealing focus.
final class GlowOverlayPanel: NSPanel {
    init(
        frame: NSRect,
        windowLevel: OverlayWindowLevel,
        hideFromScreenShare: Bool
    ) {
        super.init(
            contentRect: frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )

        isFloatingPanel = true
        hidesOnDeactivate = false
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        ignoresMouseEvents = true
        isMovable = false
        isReleasedWhenClosed = false
        alphaValue = 1.0
        level = windowLevel.nsWindowLevel
        collectionBehavior = [
            .canJoinAllSpaces,
            .fullScreenAuxiliary,
            .stationary,
            .ignoresCycle,
        ]
        sharingType = hideFromScreenShare ? .none : .readOnly
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

struct DisplaySlot {
    let label: String
    let screen: NSScreen
    let isSimulated: Bool
    let panel: GlowOverlayPanel
    let view: MetalGlowView
}

/// Manages one click-through Metal NSPanel per attached display (plus optional
/// simulated extra displays when benchmarking dual-display load on a 1-display VM).
final class OverlayPanelManager {
    private let metalContext: SharedMetalContext
    private let envelopeGenerator: FakeEnvelopeGenerator
    private let logger: SpikeLogger
    let telemetry: FrameTelemetry

    private(set) var slots: [DisplaySlot] = []
    private var settings: RenderSettings
    private var windowLevel: OverlayWindowLevel
    private var hideFromScreenShare: Bool
    private var simulatedDisplays: Int
    private var isActiveRendering: Bool = false

    init(
        metalContext: SharedMetalContext,
        envelopeGenerator: FakeEnvelopeGenerator,
        settings: RenderSettings,
        windowLevel: OverlayWindowLevel,
        hideFromScreenShare: Bool,
        simulatedDisplays: Int,
        logger: SpikeLogger
    ) {
        self.metalContext = metalContext
        self.envelopeGenerator = envelopeGenerator
        self.settings = settings
        self.windowLevel = windowLevel
        self.hideFromScreenShare = hideFromScreenShare
        self.simulatedDisplays = simulatedDisplays
        self.logger = logger
        self.telemetry = FrameTelemetry()

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleScreenParametersChanged(_:)),
            name: NSApplication.didChangeScreenParametersNotification,
            object: nil
        )
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
        teardownPanels()
    }

    func rebuildPanels() {
        teardownPanels()

        let screens = NSScreen.screens
        for (idx, screen) in screens.enumerated() {
            let label = "display-\(idx) (\(Int(screen.frame.width))x\(Int(screen.frame.height))@\(Int(screen.backingScaleFactor))x)"
            let slot = createSlot(screen: screen, label: label, isSimulated: false)
            slots.append(slot)
            logger.log(
                "panel_created label=\(label) frame=\(NSStringFromRect(screen.frame)) windowNumber=\(slot.panel.windowNumber) level=\(slot.panel.level.rawValue) sharingType=\(slot.panel.sharingType.rawValue) safeAreaTop=\(screen.safeAreaInsets.top) maxFPS=\(screen.maximumFramesPerSecond)"
            )
        }

        // If running on a single-display VM and --simulate-displays N > screens.count,
        // create additional full-size Metal overlay panels to stress-test multi-display GPU/CPU load.
        if simulatedDisplays > screens.count, let baseScreen = screens.first {
            for simIdx in screens.count..<simulatedDisplays {
                let label = "simulated-display-\(simIdx) (\(Int(baseScreen.frame.width))x\(Int(baseScreen.frame.height))@\(Int(baseScreen.backingScaleFactor))x)"
                let slot = createSlot(screen: baseScreen, label: label, isSimulated: true)
                slots.append(slot)
                logger.log(
                    "panel_created_simulated label=\(label) frame=\(NSStringFromRect(baseScreen.frame)) windowNumber=\(slot.panel.windowNumber)"
                )
            }
        }

        if isActiveRendering {
            startRendering()
        }
    }

    private func createSlot(screen: NSScreen, label: String, isSimulated: Bool) -> DisplaySlot {
        let panel = GlowOverlayPanel(
            frame: screen.frame,
            windowLevel: windowLevel,
            hideFromScreenShare: hideFromScreenShare
        )
        let localBounds = NSRect(origin: .zero, size: screen.frame.size)
        let view = MetalGlowView(
            frame: localBounds,
            metalContext: metalContext,
            envelopeGenerator: envelopeGenerator,
            settings: settings,
            telemetry: telemetry,
            displayLabel: label
        )
        panel.contentView = view
        panel.setFrame(screen.frame, display: true)
        panel.orderFrontRegardless()
        return DisplaySlot(label: label, screen: screen, isSimulated: isSimulated, panel: panel, view: view)
    }

    func teardownPanels() {
        for slot in slots {
            slot.view.stopCompletely()
            slot.panel.orderOut(nil)
            slot.panel.close()
        }
        slots.removeAll()
    }

    func startRendering() {
        isActiveRendering = true
        for slot in slots {
            slot.view.startRendering()
        }
    }

    func enterSilentIdle() {
        isActiveRendering = false
        for slot in slots {
            slot.view.enterSilentIdle()
        }
    }

    func renderSingleFrameNow(forceNonSilent: Bool = false) {
        for slot in slots {
            slot.view.renderSingleFrameNow(forceNonSilent: forceNonSilent)
        }
    }

    func updateSettings(_ mutate: (inout RenderSettings) -> Void) {
        mutate(&settings)
        for slot in slots {
            slot.view.settings = settings
        }
    }

    var currentSettings: RenderSettings { settings }

    func setHideFromScreenShare(_ hidden: Bool) {
        hideFromScreenShare = hidden
        let target: NSWindow.SharingType = hidden ? .none : .readOnly
        for slot in slots {
            slot.panel.sharingType = target
        }
        logger.log("sharing_type_changed hideFromScreenShare=\(hidden) rawValue=\(target.rawValue)")
    }

    var isHiddenFromScreenShare: Bool { hideFromScreenShare }

    var anyDisplayLinkRunning: Bool {
        slots.contains { $0.view.isDisplayLinkRunning }
    }

    @objc private func handleScreenParametersChanged(_ notification: Notification) {
        logger.log("screen_parameters_changed count=\(NSScreen.screens.count) rebuilding_panels")
        rebuildPanels()
    }
}
