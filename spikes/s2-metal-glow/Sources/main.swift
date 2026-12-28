import AppKit
import Foundation

final class SpikeAppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let config: SpikeConfig
    private let logger: SpikeLogger
    private var metalContext: SharedMetalContext!
    private var envelopeGenerator: FakeEnvelopeGenerator!
    private var panelManager: OverlayPanelManager!
    private var statusItem: NSStatusItem?
    private var statsMenuItem: NSMenuItem?
    private var lastMenuSample: ProcessUsageSnapshot?

    init(config: SpikeConfig, logger: SpikeLogger) {
        self.config = config
        self.logger = logger
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        logger.log(
            "app_launched pid=\(ProcessInfo.processInfo.processIdentifier) mode=\(config.mode.rawValue) style=\(config.style.rawValue) geometry=\(config.geometry.rawValue) notch=\(config.notchMode.rawValue) fps=\(config.targetFPS) driver=\(config.driver.rawValue) lean=\(config.leanEncode) skipEpsilon=\(config.skipEpsilon) hideScreenShare=\(config.hideFromScreenShare) screens=\(NSScreen.screens.count) simDisplays=\(config.simulatedDisplays)"
        )

        let metallibURL = resolveShaderResource(name: "GlowShaders", ext: "metallib")
        let metalSourceURL = resolveShaderResource(name: "GlowShaders", ext: "metal")
        guard metallibURL != nil || metalSourceURL != nil else {
            logger.log("fatal_error neither GlowShaders.metallib nor GlowShaders.metal found in bundle resources")
            NSApp.terminate(nil)
            return
        }

        do {
            metalContext = try SharedMetalContext(metallibURL: metallibURL, metalSourceURL: metalSourceURL)
            let shaderSrcDesc = metallibURL?.path ?? metalSourceURL?.path ?? "unknown"
            logger.log("metal_init device=\"\(metalContext.device.name)\" unifiedMemory=\(metalContext.device.hasUnifiedMemory) shader=\"\(shaderSrcDesc)\"")
        } catch {
            logger.log("metal_init_failed error=\(error.localizedDescription)")
            NSApp.terminate(nil)
            return
        }

        envelopeGenerator = FakeEnvelopeGenerator(mode: config.envelopeMode)
        let defaultPalette: ColorPalette = (config.style == .g8Aurora) ? .aurora : .lyrelight
        let initialSettings = RenderSettings(
            style: config.style,
            palette: defaultPalette,
            notchMode: config.notchMode,
            showNotchPill: config.showNotchPill,
            geometry: config.geometry,
            renderScale: config.renderScale,
            targetFPS: config.targetFPS,
            intensity: config.intensity,
            thicknessScale: config.thicknessScale,
            driver: config.driver,
            leanEncode: config.leanEncode,
            skipEpsilon: config.skipEpsilon
        )

        panelManager = OverlayPanelManager(
            metalContext: metalContext,
            envelopeGenerator: envelopeGenerator,
            settings: initialSettings,
            windowLevel: config.windowLevel,
            hideFromScreenShare: config.hideFromScreenShare,
            simulatedDisplays: config.simulatedDisplays,
            maxDisplays: config.maxDisplays,
            logger: logger
        )
        panelManager.rebuildPanels()

        if config.mode == .benchmark {
            // A main-queue block would starve the main queue during the runner's nested run loops.
            Timer.scheduledTimer(withTimeInterval: 0.25, repeats: false) { [weak self] _ in
                guard let self else { return }
                let runner = BenchmarkRunner(
                    config: self.config,
                    metalContext: self.metalContext,
                    envelopeGenerator: self.envelopeGenerator,
                    panelManager: self.panelManager,
                    logger: self.logger
                )
                runner.runAll()
                NSApp.terminate(nil)
            }
        } else {
            setupStatusBarMenu()
            if config.envelopeMode == .silent {
                panelManager.enterSilentIdle()
            } else {
                panelManager.startRendering()
            }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        panelManager?.teardownPanels()
        logger.log("app_terminated")
    }

    private func resolveShaderResource(name: String, ext: String) -> URL? {
        if let resURL = Bundle.main.url(forResource: name, withExtension: ext) {
            return resURL
        }
        let execDir = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent()
        let adjacent = execDir.appendingPathComponent("\(name).\(ext)")
        if FileManager.default.fileExists(atPath: adjacent.path) {
            return adjacent
        }
        return nil
    }

    // MARK: - Interactive HITL Menu Bar Controls (zero background polling)

    private func setupStatusBarMenu() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.title = "✦ S2"
        let menu = NSMenu()
        menu.delegate = self
        item.menu = menu
        statusItem = item
        rebuildMenu(menu)
    }

    func menuWillOpen(_ menu: NSMenu) {
        rebuildMenu(menu)
    }

    private func rebuildMenu(_ menu: NSMenu) {
        menu.removeAllItems()
        let s = panelManager.currentSettings

        let nowUsage = ProcessUsageSnapshot.capture()
        var cpuText = "open menu again for ΔCPU"
        if let prev = lastMenuSample {
            let wall = max(0.05, nowUsage.wallTime - prev.wallTime)
            let dCpu = (nowUsage.userCpuSec - prev.userCpuSec) + (nowUsage.sysCpuSec - prev.sysCpuSec)
            cpuText = String(format: "%.2f%% CPU", (dCpu / wall) * 100.0)
        }
        lastMenuSample = nowUsage

        let linkState = panelManager.anyDisplayLinkRunning ? "ACTIVE" : "STOPPED (0 callbacks)"
        let info = NSMenuItem(
            title: "Displays: \(panelManager.slots.count) | \(s.driver.rawValue) \(s.targetFPS) Hz | Link: \(linkState) | \(cpuText) | \(String(format: "%.1f", nowUsage.rssMB)) MB",
            action: nil,
            keyEquivalent: ""
        )
        info.isEnabled = false
        menu.addItem(info)
        menu.addItem(.separator())

        // Glow Styles
        let styleHeader = NSMenuItem(title: "Glow Style", action: nil, keyEquivalent: "")
        styleHeader.isEnabled = false
        menu.addItem(styleHeader)
        for style in GlowStyle.allCases {
            let mi = NSMenuItem(title: "  " + style.displayName, action: #selector(selectStyle(_:)), keyEquivalent: "")
            mi.target = self
            mi.representedObject = style.rawValue
            mi.state = (s.style == style) ? .on : .off
            menu.addItem(mi)
        }
        menu.addItem(.separator())

        // Envelope / Silent Idle
        let envHeader = NSMenuItem(title: "Fake Envelope", action: nil, keyEquivalent: "")
        envHeader.isEnabled = false
        menu.addItem(envHeader)
        for mode in EnvelopeMode.allCases {
            let mi = NSMenuItem(title: "  " + mode.rawValue, action: #selector(selectEnvelope(_:)), keyEquivalent: "")
            mi.target = self
            mi.representedObject = mode.rawValue
            mi.state = (envelopeGenerator.mode == mode) ? .on : .off
            menu.addItem(mi)
        }
        menu.addItem(.separator())

        // Palette
        let palHeader = NSMenuItem(title: "Color Palette", action: nil, keyEquivalent: "")
        palHeader.isEnabled = false
        menu.addItem(palHeader)
        for pal in ColorPalette.allCases {
            let mi = NSMenuItem(title: "  " + pal.displayName, action: #selector(selectPalette(_:)), keyEquivalent: "")
            mi.target = self
            mi.representedObject = pal.rawValue
            mi.state = (s.palette == pal) ? .on : .off
            menu.addItem(mi)
        }
        menu.addItem(.separator())

        // Mocked Notch & Screen Share toggles
        let notchItem = NSMenuItem(
            title: "Mocked Notch Safe Area",
            action: #selector(toggleMockNotch),
            keyEquivalent: ""
        )
        notchItem.target = self
        notchItem.state = (s.notchMode == .mock) ? .on : .off
        menu.addItem(notchItem)

        let notchPillItem = NSMenuItem(
            title: "Show Mocked Notch Pill Silhouette",
            action: #selector(toggleNotchPill),
            keyEquivalent: ""
        )
        notchPillItem.target = self
        notchPillItem.state = s.showNotchPill ? .on : .off
        menu.addItem(notchPillItem)

        let shareItem = NSMenuItem(
            title: "Hide from Screen Sharing (FR-LD-08)",
            action: #selector(toggleScreenShare),
            keyEquivalent: ""
        )
        shareItem.target = self
        shareItem.state = panelManager.isHiddenFromScreenShare ? .on : .off
        menu.addItem(shareItem)

        let geomItem = NSMenuItem(
            title: "Border-Frame Optimization (skip interior tiles)",
            action: #selector(toggleGeometry),
            keyEquivalent: ""
        )
        geomItem.target = self
        geomItem.state = (s.geometry == .borderFrame) ? .on : .off
        menu.addItem(geomItem)

        menu.addItem(.separator())

        // Frame driver and per-frame cost levers (ticket #24)
        let driverHeader = NSMenuItem(title: "Frame Driver", action: nil, keyEquivalent: "")
        driverHeader.isEnabled = false
        menu.addItem(driverHeader)
        for driver in FrameDriver.allCases {
            let mi = NSMenuItem(title: "  " + driver.displayName, action: #selector(selectDriver(_:)), keyEquivalent: "")
            mi.target = self
            mi.representedObject = driver.rawValue
            mi.state = (s.driver == driver) ? .on : .off
            menu.addItem(mi)
        }
        let leanItem = NSMenuItem(title: "Lean Encode (reuse pass, sample GPU time)", action: #selector(toggleLean), keyEquivalent: "")
        leanItem.target = self
        leanItem.state = s.leanEncode ? .on : .off
        menu.addItem(leanItem)
        let skipItem = NSMenuItem(title: "Skip Unchanged Frames (envelope ε 0.02)", action: #selector(toggleSkip), keyEquivalent: "")
        skipItem.target = self
        skipItem.state = s.skipEpsilon > 0 ? .on : .off
        menu.addItem(skipItem)

        menu.addItem(.separator())

        // FPS options
        for fps in [20, 30, 60, 120] {
            let mi = NSMenuItem(title: "Target FPS: \(fps) Hz", action: #selector(selectFPS(_:)), keyEquivalent: "")
            mi.target = self
            mi.tag = fps
            mi.state = (s.targetFPS == fps) ? .on : .off
            menu.addItem(mi)
        }

        menu.addItem(.separator())
        let quit = NSMenuItem(title: "Quit Lyrelight S2 Spike", action: #selector(quitApp), keyEquivalent: "q")
        quit.target = self
        menu.addItem(quit)
    }

    @objc private func selectStyle(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let style = GlowStyle(rawValue: raw) else { return }
        panelManager.updateSettings { s in
            s.style = style
            if style == .g8Aurora && s.palette == .lyrelight {
                s.palette = .aurora
            } else if style == .g1Pulse && s.palette == .aurora {
                s.palette = .lyrelight
            }
        }
        if envelopeGenerator.mode != .silent {
            panelManager.startRendering()
        }
    }

    @objc private func selectEnvelope(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let mode = EnvelopeMode(rawValue: raw) else { return }
        envelopeGenerator.mode = mode
        if mode == .silent {
            panelManager.enterSilentIdle()
        } else {
            panelManager.startRendering()
        }
    }

    @objc private func selectPalette(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let pal = ColorPalette(rawValue: raw) else { return }
        panelManager.updateSettings { $0.palette = pal }
    }

    @objc private func toggleMockNotch() {
        panelManager.updateSettings { s in
            s.notchMode = (s.notchMode == .mock) ? .real : .mock
        }
    }

    @objc private func toggleNotchPill() {
        panelManager.updateSettings { $0.showNotchPill.toggle() }
    }

    @objc private func toggleScreenShare() {
        panelManager.setHideFromScreenShare(!panelManager.isHiddenFromScreenShare)
    }

    @objc private func toggleGeometry() {
        panelManager.updateSettings { s in
            s.geometry = (s.geometry == .borderFrame) ? .fullscreen : .borderFrame
        }
    }

    @objc private func selectDriver(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let driver = FrameDriver(rawValue: raw) else { return }
        panelManager.updateSettings { $0.driver = driver }
    }

    @objc private func toggleLean() {
        panelManager.updateSettings { $0.leanEncode.toggle() }
    }

    @objc private func toggleSkip() {
        panelManager.updateSettings { s in
            s.skipEpsilon = s.skipEpsilon > 0 ? 0 : 0.02
        }
    }

    @objc private func selectFPS(_ sender: NSMenuItem) {
        panelManager.updateSettings { $0.targetFPS = sender.tag }
    }

    @objc private func quitApp() {
        NSApp.terminate(nil)
    }
}

let config = SpikeConfig.parse(arguments: CommandLine.arguments)
let logger = SpikeLogger(path: config.logPath)
let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let delegate = SpikeAppDelegate(config: config, logger: logger)
app.delegate = delegate
app.run()
