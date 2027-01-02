import AppKit
import Combine
import Foundation

/// Shell adapter that produces player observations for the core evaluator.
/// Implementations run on the now-playing poll queue, off the main thread.
protocol PlayerSource: AnyObject, Sendable {
    func observePlayers(promptForAutomation: Bool) -> [PlayerObservation]
    func loadArtwork(for snapshot: TrackSnapshot) -> Data?
    func setPlaying(_ playing: Bool, player: PlayerId)
    func seek(player: PlayerId, positionMs: Double)
    /// Cheap position read for lyrics seek snap. Default is unused.
    func readPlaybackClock(player: PlayerId) -> (positionMs: Double, playing: Bool)?
}

extension PlayerSource {
    func readPlaybackClock(player: PlayerId) -> (positionMs: Double, playing: Bool)? {
        nil
    }
}

/// Result of one background poll, published onto the main actor.
struct NowPlayingPollResult: Sendable {
    var evaluation: NowPlayingEvaluation
    var artworkData: Data?
    var artworkChanged: Bool
}

/// Apple Events and player polling stay on this queue, off the main thread.
final class NowPlayingPollLoop: @unchecked Sendable {
    private let source: PlayerSource
    private let queue = DispatchQueue(label: "app.lyrelight.now-playing")
    private var timer: DispatchSourceTimer?
    private var previous: TrackSnapshot?
    private var lastPollUptimeNs: UInt64 = 0
    private var lastArtworkTrackId: String?
    private var latestEvaluation: NowPlayingEvaluation

    init(source: PlayerSource) {
        self.source = source
        self.latestEvaluation = evaluateNowPlaying(
            observations: [
                PlayerObservation(player: .spotify, running: false, automation: .unknown, snapshot: nil),
                PlayerObservation(player: .music, running: false, automation: .unknown, snapshot: nil),
            ],
            previous: nil,
            elapsedMs: 0
        )
    }

    func start(onResult: @escaping @Sendable (NowPlayingPollResult) -> Void) {
        queue.async { [weak self] in
            guard let self else { return }
            onResult(self.pollOnce())
        }
        let interval = DispatchTimeInterval.milliseconds(Int(playbackPollIntervalMs()))
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + interval, repeating: interval)
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            onResult(self.pollOnce())
        }
        timer.resume()
        self.timer = timer
    }

    func stop() {
        timer?.cancel()
        timer = nil
    }

    func togglePlayPause(onResult: @escaping @Sendable (NowPlayingPollResult) -> Void) {
        queue.async { [weak self] in
            guard let self, let selected = self.latestEvaluation.selected else { return }
            self.source.setPlaying(!selected.playing, player: selected.player)
            onResult(self.pollOnce())
        }
    }

    func seek(toPositionMs positionMs: Double, onResult: @escaping @Sendable (NowPlayingPollResult) -> Void) {
        queue.async { [weak self] in
            guard let self, let selected = self.latestEvaluation.selected else { return }
            self.source.seek(player: selected.player, positionMs: positionMs)
            onResult(self.pollOnce())
        }
    }

    /// One poll on the poll queue. Tests wait for this to finish.
    func pollOnceSync() -> NowPlayingPollResult {
        queue.sync { pollOnce() }
    }

    func readPlaybackClock(
        player: PlayerId,
        completion: @escaping @Sendable ((positionMs: Double, playing: Bool)?) -> Void
    ) {
        queue.async { [weak self] in
            completion(self?.source.readPlaybackClock(player: player))
        }
    }

    var lastPollUptimeNsSnapshot: UInt64 {
        queue.sync { lastPollUptimeNs }
    }

    private func pollOnce() -> NowPlayingPollResult {
        let now = DispatchTime.now().uptimeNanoseconds
        let elapsedMs = lastPollUptimeNs == 0 ? 0 : (now &- lastPollUptimeNs) / 1_000_000
        lastPollUptimeNs = now

        let observations = source.observePlayers(promptForAutomation: true)
        let next = evaluateNowPlaying(
            observations: observations,
            previous: previous,
            elapsedMs: elapsedMs
        )
        previous = next.selected
        latestEvaluation = next

        var artworkData: Data?
        var artworkChanged = false
        if let selected = next.selected {
            if lastArtworkTrackId != selected.trackId {
                lastArtworkTrackId = selected.trackId
                artworkData = source.loadArtwork(for: selected)
                artworkChanged = true
            }
        } else if lastArtworkTrackId != nil {
            lastArtworkTrackId = nil
            artworkChanged = true
        }

        return NowPlayingPollResult(
            evaluation: next,
            artworkData: artworkData,
            artworkChanged: artworkChanged
        )
    }
}

/// Polls players every 500 ms on a background queue and publishes popover state.
@MainActor
final class NowPlayingController: ObservableObject {
    @Published private(set) var evaluation: NowPlayingEvaluation
    @Published private(set) var artwork: NSImage?
    @Published private(set) var displayedPositionMs: Double = 0

    private let pollLoop: NowPlayingPollLoop
    private var positionTimer: Timer?
    weak var lyrics: LyricsController?

    init(source: PlayerSource) {
        self.pollLoop = NowPlayingPollLoop(source: source)
        self.evaluation = evaluateNowPlaying(
            observations: [
                PlayerObservation(player: .spotify, running: false, automation: .unknown, snapshot: nil),
                PlayerObservation(player: .music, running: false, automation: .unknown, snapshot: nil),
            ],
            previous: nil,
            elapsedMs: 0
        )
    }

    func start() {
        pollLoop.start { [weak self] result in
            Task { @MainActor in
                self?.apply(result)
            }
        }
        positionTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.refreshDisplayedPosition()
            }
        }
    }

    func stop() {
        pollLoop.stop()
        positionTimer?.invalidate()
        positionTimer = nil
    }

    func togglePlayPause() {
        pollLoop.togglePlayPause { [weak self] result in
            Task { @MainActor in
                self?.apply(result)
            }
        }
    }

    func seek(toPositionMs positionMs: Double) {
        pollLoop.seek(toPositionMs: positionMs) { [weak self] result in
            Task { @MainActor in
                self?.apply(result)
            }
        }
    }

    /// Runs one poll off the main thread. Tests call this with a fake source.
    func pollOnce() {
        apply(pollLoop.pollOnceSync())
    }

    /// Position sample used by the lyrics overlay to snap after a seek.
    /// Apple Events stay on the now-playing poll queue.
    func readSelectedClock(
        completion: @escaping @Sendable ((positionMs: Double, playing: Bool)?) -> Void
    ) {
        guard let selected = evaluation.selected else {
            completion(nil)
            return
        }
        pollLoop.readPlaybackClock(player: selected.player, completion: completion)
    }

    private func apply(_ result: NowPlayingPollResult) {
        evaluation = result.evaluation
        if result.artworkChanged {
            artwork = result.artworkData.flatMap { NSImage(data: $0) }
        }
        refreshDisplayedPosition()
        lyrics?.syncFromNowPlaying()
    }

    private func refreshDisplayedPosition() {
        guard let selected = evaluation.selected else {
            displayedPositionMs = 0
            return
        }
        let last = pollLoop.lastPollUptimeNsSnapshot
        let elapsedMs = last == 0 ? 0 : (DispatchTime.now().uptimeNanoseconds &- last) / 1_000_000
        displayedPositionMs = interpolatedPositionMs(snapshot: selected, elapsedMs: elapsedMs)
    }
}

enum SystemSettingsOpener {
    static let automationURLs = [
        "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_Automation",
        "x-apple.systempreferences:com.apple.preference.security?Privacy_Automation",
    ]

    static func openAutomation() {
        for raw in automationURLs {
            if let url = URL(string: raw), NSWorkspace.shared.open(url) {
                return
            }
        }
    }
}

enum PlaybackTimeFormat {
    static func mmss(_ milliseconds: Double) -> String {
        let total = max(0, Int(milliseconds / 1000.0))
        return String(format: "%d:%02d", total / 60, total % 60)
    }
}
