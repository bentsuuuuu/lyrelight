import AppKit

@MainActor
final class GlowOverlayPanel: NSPanel {
    init(frame: NSRect) {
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
        level = .screenSaver
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        sharingType = .none
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

@MainActor
final class GlowOverlayManager {
    private let metal: SharedGlowMetal
    private var panels: [(panel: GlowOverlayPanel, view: GlowMetalView)] = []

    init(metal: SharedGlowMetal) {
        self.metal = metal
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(screensChanged),
            name: NSApplication.didChangeScreenParametersNotification,
            object: nil
        )
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    func rebuild(target: DisplayTarget) {
        teardown()
        for info in DisplayCatalog.attached() where displayMatchesTarget(target: target, isBuiltin: info.isBuiltin) {
            let panel = GlowOverlayPanel(frame: info.frame)
            let view = GlowMetalView(frame: NSRect(origin: .zero, size: info.frame.size), metal: metal)
            view.applyMockedNotch = info.isBuiltin
            panel.contentView = view
            panel.setFrame(info.frame, display: true)
            panel.orderFrontRegardless()
            panels.append((panel, view))
        }
    }

    func teardown() {
        for slot in panels {
            slot.view.stopCompletely()
            slot.panel.orderOut(nil)
            slot.panel.close()
        }
        panels.removeAll()
    }

    func startRendering() {
        for slot in panels { slot.view.startRendering() }
    }

    func enterSilentIdle() {
        for slot in panels { slot.view.enterSilentIdle() }
    }

    func apply(_ state: GlowDrawState) {
        for slot in panels { slot.view.frameState = state }
    }

    var anyDisplayLinkRunning: Bool {
        panels.contains { $0.view.isDisplayLinkRunning }
    }

    var panelCount: Int { panels.count }

    @objc private func screensChanged() {
        // GlowController rebuilds with the current display target.
        NotificationCenter.default.post(name: .lyrelightScreensChanged, object: nil)
    }
}

extension Notification.Name {
    static let lyrelightScreensChanged = Notification.Name("app.lyrelight.screensChanged")
}
