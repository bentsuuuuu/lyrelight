import AppKit
import Combine
import Foundation
import QuartzCore

/// Owns Glow session start/stop, palette cross-fade, and overlay rendering.
@MainActor
final class GlowController: ObservableObject {
    @Published var settings: GlowSettings
    @Published private(set) var permission: SystemAudioPermission
    @Published private(set) var sessionRunning = false
    @Published private(set) var displayLinkRunning = false

    private let nowPlaying: NowPlayingController
    private let pipeline = GlowAudioPipeline()
    private var overlay: GlowOverlayManager?
    private var displayTimer: Timer?
    private var paletteFrom: GlowPalette
    private var paletteTo: GlowPalette
    private var paletteStartedAt: CFTimeInterval = 0
    private var cancellables: [AnyCancellable] = []
    private var startingTap = false
    private var overlayLive = false

    init(nowPlaying: NowPlayingController) {
        self.nowPlaying = nowPlaying
        self.settings = GlowSettingsStore.load()
        self.permission = SystemAudioPermissionStore.load()
        let fallback = extractGlowPalette(pixels: Data())
        self.paletteFrom = fallback
        self.paletteTo = fallback
        pipeline.onPermission = { [weak self] permission in
            Task { @MainActor in
                self?.permission = permission
                SystemAudioPermissionStore.save(permission)
                self?.syncSession()
            }
        }
    }

    func start() {
        do {
            overlay = GlowOverlayManager(metal: try SharedGlowMetal())
        } catch {
            overlay = nil
        }
        nowPlaying.$evaluation
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.syncSession()
            }
            .store(in: &cancellables)
        nowPlaying.$artwork
            .receive(on: RunLoop.main)
            .sink { [weak self] image in
                self?.updatePalette(from: image)
            }
            .store(in: &cancellables)
        NotificationCenter.default.addObserver(
            forName: .lyrelightScreensChanged,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.rebuildDisplays()
            }
        }
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.refreshReduceMotion()
            }
        }
        NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.retryPermissionIfNeeded()
            }
        }
        refreshReduceMotion()
        syncSession()
    }

    func updateSettings(_ mutate: (inout GlowSettings) -> Void) {
        var next = settings
        mutate(&next)
        settings = clampGlowSettings(settings: next)
        GlowSettingsStore.save(settings)
        pipeline.setAttackRelease(attackMs: settings.attackMs, releaseMs: settings.releaseMs)
        rebuildDisplays()
        syncSession()
    }

    func systemAudioRow() -> ChecklistRow {
        systemAudioChecklistRow(permission: permission)
    }

    func popoverAppeared() {
        retryPermissionIfNeeded()
        refreshReduceMotion()
    }

    private func refreshReduceMotion() {
        let reduce = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if settings.reduceMotion != reduce {
            updateSettings { $0.reduceMotion = reduce }
        } else {
            settings.reduceMotion = reduce
        }
    }

    private func retryPermissionIfNeeded() {
        guard permission == .denied || permission == .unknown || permission == .notDetermined else {
            return
        }
        permission = .unknown
        SystemAudioPermissionStore.save(.unknown)
        syncSession()
    }

    private func automationDenied() -> Bool {
        nowPlaying.evaluation.checklist.automation.tone == .red
    }

    private func syncSession() {
        let playing = nowPlaying.evaluation.selected?.playing == true
        let shouldRun = glowSessionShouldRun(
            enabled: settings.enabled,
            permission: permission,
            trackPlaying: playing,
            automationDenied: automationDenied()
        ) && glowModuleAllowed(permission: permission, enabled: settings.enabled)
        if shouldRun {
            if pipeline.isRunning {
                sessionRunning = true
                startDisplayTimer()
                // Now-playing publishes every 500 ms. Rebuilding here tore down
                // the Metal overlay on that poll clock, so G1 pulsed at 120 BPM
                // on every song instead of following the tapped audio.
                if !overlayLive {
                    rebuildDisplays()
                } else {
                    tickRender()
                }
                return
            }
            if startingTap { return }
            startingTap = true
            let pipeline = self.pipeline
            DispatchQueue.global(qos: .userInitiated).async {
                let result: Result<Void, Error>
                do {
                    try pipeline.start()
                    result = .success(())
                } catch {
                    result = .failure(error)
                }
                Task { @MainActor in
                    self.startingTap = false
                    switch result {
                    case .success:
                        self.permission = .allowed
                        SystemAudioPermissionStore.save(.allowed)
                        self.syncSession()
                    case .failure:
                        self.permission = .denied
                        SystemAudioPermissionStore.save(.denied)
                        self.stopSession()
                    }
                }
            }
        } else {
            stopSession()
        }
    }

    private func stopSession() {
        stopDisplayTimer()
        pipeline.stop()
        overlay?.enterSilentIdle()
        overlay?.teardown()
        overlayLive = false
        sessionRunning = false
        displayLinkRunning = false
    }

    private func startDisplayTimer() {
        guard displayTimer == nil else { return }
        let timer = Timer(timeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.tickRender()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        displayTimer = timer
    }

    private func stopDisplayTimer() {
        displayTimer?.invalidate()
        displayTimer = nil
    }

    private func rebuildDisplays() {
        guard sessionRunning || pipeline.isRunning else { return }
        overlay?.rebuild(target: settings.displayTarget)
        overlay?.startRendering()
        overlayLive = (overlay?.panelCount ?? 0) > 0
        displayLinkRunning = overlay?.anyDisplayLinkRunning ?? false
        if sessionRunning {
            tickRender()
        }
    }

    private func tickRender() {
        guard sessionRunning else { return }
        let frame = pipeline.snapshot()
        if frame.is_silent != 0 {
            overlay?.enterSilentIdle()
            displayLinkRunning = false
            return
        }
        if overlay?.anyDisplayLinkRunning != true {
            overlay?.startRendering()
        }
        displayLinkRunning = overlay?.anyDisplayLinkRunning ?? false
        let t = paletteProgress()
        let palette = lerpGlowPalette(from: paletteFrom, to: paletteTo, t: t)
        let time = Float(CACurrentMediaTime())
        var draw = GlowDrawState()
        draw.beat = visualDriveBeat(
            settings: settings,
            envelope: frame.envelope,
            loudness: frame.loudness,
            timeS: time
        )
        draw.loudness = visualDriveLoudness(
            settings: settings,
            envelope: frame.envelope,
            loudness: frame.loudness,
            timeS: time
        )
        draw.intensity = settings.glow
        draw.thickness = settings.thickness
        draw.shaderId = glowShaderId(settings: settings)
        draw.singleColor = settings.colorMode == .single
        draw.colorA = (palette.colorAR, palette.colorAG, palette.colorAB)
        draw.colorB = (palette.colorBR, palette.colorBG, palette.colorBB)
        overlay?.apply(draw)
    }

    private func updatePalette(from image: NSImage?) {
        let next = extractGlowPalette(pixels: Data(ArtworkPalette.rgbPixels(from: image)))
        paletteFrom = lerpGlowPalette(from: paletteFrom, to: paletteTo, t: paletteProgress())
        paletteTo = next
        paletteStartedAt = CACurrentMediaTime()
    }

    private func paletteProgress() -> Float {
        let elapsedMs = (CACurrentMediaTime() - paletteStartedAt) * 1000.0
        let duration = Double(paletteCrossfadeMs())
        if duration <= 0 { return 1 }
        return Float(min(1, max(0, elapsedMs / duration)))
    }
}
