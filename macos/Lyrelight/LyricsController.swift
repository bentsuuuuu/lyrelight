import AppKit
import Combine
import Foundation

/// Fetches lyrics off the main thread and drives the L1 overlay.
@MainActor
final class LyricsController: ObservableObject {
    @Published private(set) var frame: OverlayFrame
    @Published private(set) var checklist: LyricsChecklistRow
    @Published private(set) var providers: [LyricsProviderInfo]
    @Published private(set) var localFolderPath: String

    private let engine: LyricsEngine
    private let overlay = LyricsOverlayController()
    private let fetchQueue = DispatchQueue(label: "app.lyrelight.lyrics")
    private var lastTrackKey: String?
    private var fetchGeneration = 0
    private weak var nowPlaying: NowPlayingController?
    private var displayTimer: Timer?
    private var clockTimer: Timer?
    private var lastClock: (positionMs: Double, playing: Bool, uptimeNs: UInt64)?
    private var screensAsleep = false
    private var sleepObservers: [NSObjectProtocol] = []

    init(engine: LyricsEngine) {
        self.engine = engine
        self.frame = OverlayFrame(
            lineText: "",
            words: [],
            wordIndex: nil,
            fill: 0,
            estimated: false,
            agent: nil,
            backgroundText: nil,
            hasLyrics: false
        )
        self.checklist = engine.checklist()
        self.providers = engine.providers()
        self.localFolderPath = engine.localFolder()
        applyStoredProviderSettings()
    }

    func attach(nowPlaying: NowPlayingController) {
        self.nowPlaying = nowPlaying
    }

    func start() {
        displayTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 30.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.refreshOverlay()
            }
        }
        clockTimer = Timer.scheduledTimer(withTimeInterval: 0.2, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.refreshClock()
            }
        }
        observeDisplaySleep()
    }

    func stop() {
        displayTimer?.invalidate()
        clockTimer?.invalidate()
        for observer in sleepObservers {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
        }
        sleepObservers.removeAll()
        overlay.hide()
    }

    func syncFromNowPlaying() {
        guard let nowPlaying else { return }
        checklist = engine.checklist()
        guard nowPlaying.evaluation.lyricsModuleAllowed, let track = nowPlaying.evaluation.selected else {
            lastTrackKey = nil
            engine.clear()
            frame = engine.queryAt(positionMs: 0)
            overlay.hide()
            return
        }
        let key = "\(track.player)-\(track.trackId)"
        if key != lastTrackKey {
            lastTrackKey = key
            fetch(track)
        }
        refreshOverlay()
    }

    func setProviderEnabled(_ id: String, enabled: Bool) {
        _ = engine.setProviderEnabled(id: id, enabled: enabled)
        LyricsSettingsStore.setEnabled(id, enabled)
        providers = engine.providers()
        refetchCurrent()
    }

    func moveProvider(_ id: String, offset: Int) {
        var ids = providers.map(\.id)
        guard let index = ids.firstIndex(of: id) else { return }
        let next = index + offset
        guard ids.indices.contains(next) else { return }
        ids.swapAt(index, next)
        _ = engine.setProviderOrder(ids: ids)
        LyricsSettingsStore.saveOrder(ids)
        providers = engine.providers()
        refetchCurrent()
    }

    func chooseLocalFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.directoryURL = URL(fileURLWithPath: localFolderPath, isDirectory: true)
        if panel.runModal() == .OK, let url = panel.url {
            LyricsSettingsStore.setLocalFolder(url)
            engine.setLocalFolder(folder: url.path)
            localFolderPath = url.path
            refetchCurrent()
        }
    }

    private func applyStoredProviderSettings() {
        for provider in engine.providers() {
            _ = engine.setProviderEnabled(id: provider.id, enabled: LyricsSettingsStore.isEnabled(provider.id))
        }
        let stored = LyricsSettingsStore.loadOrder()
        let current = engine.providers().map(\.id)
        if Set(stored) == Set(current) {
            _ = engine.setProviderOrder(ids: stored)
        }
        let folder = LyricsSettingsStore.localFolder()
        engine.setLocalFolder(folder: folder.path)
        providers = engine.providers()
        localFolderPath = engine.localFolder()
    }

    private func refetchCurrent() {
        lastTrackKey = nil
        syncFromNowPlaying()
    }

    private func fetch(_ track: TrackSnapshot) {
        fetchGeneration += 1
        let generation = fetchGeneration
        let query = LyricsQuery(
            title: track.title,
            artist: track.artist,
            album: track.album,
            durationMs: track.durationMs
        )
        fetchQueue.async { [engine] in
            let result = engine.fetch(query: query)
            Task { @MainActor in
                guard generation == self.fetchGeneration else { return }
                self.checklist = result.checklist
                self.refreshOverlay()
            }
        }
    }

    private func refreshClock() {
        guard let nowPlaying, nowPlaying.evaluation.selected != nil else { return }
        nowPlaying.readSelectedClock { [weak self] clock in
            Task { @MainActor in
                guard let self else { return }
                if let clock {
                    self.lastClock = (
                        positionMs: clock.positionMs,
                        playing: clock.playing,
                        uptimeNs: DispatchTime.now().uptimeNanoseconds
                    )
                } else if let nowPlaying = self.nowPlaying, let track = nowPlaying.evaluation.selected {
                    self.lastClock = (
                        positionMs: nowPlaying.displayedPositionMs,
                        playing: track.playing,
                        uptimeNs: DispatchTime.now().uptimeNanoseconds
                    )
                }
            }
        }
    }

    private func refreshOverlay() {
        guard let nowPlaying, nowPlaying.evaluation.lyricsModuleAllowed else {
            overlay.update(
                OverlayFrame(
                    lineText: "",
                    words: [],
                    wordIndex: nil,
                    fill: 0,
                    estimated: false,
                    agent: nil,
                    backgroundText: nil,
                    hasLyrics: false
                )
            )
            return
        }
        var position = nowPlaying.displayedPositionMs
        if let clock = lastClock, clock.playing {
            let elapsed = (DispatchTime.now().uptimeNanoseconds &- clock.uptimeNs) / 1_000_000
            position = clock.positionMs + Double(elapsed)
        }
        // Seek snap: if now-playing jumped, follow it immediately.
        if abs(position - nowPlaying.displayedPositionMs) > 300 {
            position = nowPlaying.displayedPositionMs
        }
        frame = engine.queryAt(positionMs: position)
        if screensAsleep {
            overlay.hide()
        } else {
            overlay.update(frame)
        }
        checklist = engine.checklist()
    }

    /// #16: when keep-awake is off (this slice has no keep-awake) and the
    /// display blanks, hide the overlay.
    private func observeDisplaySleep() {
        let center = NSWorkspace.shared.notificationCenter
        sleepObservers.append(
            center.addObserver(
                forName: NSWorkspace.screensDidSleepNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor in
                    self?.screensAsleep = true
                    self?.overlay.hide()
                }
            }
        )
        sleepObservers.append(
            center.addObserver(
                forName: NSWorkspace.screensDidWakeNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor in
                    self?.screensAsleep = false
                    self?.refreshOverlay()
                }
            }
        )
    }
}
