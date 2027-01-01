import AppKit
import Combine
import Foundation

/// Shell adapter that produces player observations for the core evaluator.
protocol PlayerSource: AnyObject {
    func observePlayers(promptForAutomation: Bool) -> [PlayerObservation]
    func loadArtwork(for snapshot: TrackSnapshot) -> Data?
    func setPlaying(_ playing: Bool, player: PlayerId)
    func seek(player: PlayerId, positionMs: Double)
}

/// Polls players every 500 ms on a background queue and publishes popover state.
final class NowPlayingController: ObservableObject {
    @Published private(set) var evaluation: NowPlayingEvaluation
    @Published private(set) var artwork: NSImage?
    @Published private(set) var displayedPositionMs: Double = 0

    private let source: PlayerSource
    private let pollQueue = DispatchQueue(label: "app.lyrelight.now-playing")
    private var timer: DispatchSourceTimer?
    private var previous: TrackSnapshot?
    private var lastPollUptimeNs: UInt64 = DispatchTime.now().uptimeNanoseconds
    private var lastArtworkTrackId: String?
    private var latestEvaluation: NowPlayingEvaluation
    private var positionTimer: Timer?

    init(source: PlayerSource) {
        self.source = source
        let initial = evaluateNowPlaying(
            observations: [
                PlayerObservation(player: .spotify, running: false, automation: .unknown, snapshot: nil),
                PlayerObservation(player: .music, running: false, automation: .unknown, snapshot: nil),
            ],
            previous: nil,
            elapsedMs: 0
        )
        self.evaluation = initial
        self.latestEvaluation = initial
    }

    func start() {
        pollQueue.async { [weak self] in
            self?.pollOnce()
        }
        let interval = DispatchTimeInterval.milliseconds(Int(playbackPollIntervalMs()))
        let timer = DispatchSource.makeTimerSource(queue: pollQueue)
        timer.schedule(deadline: .now() + interval, repeating: interval)
        timer.setEventHandler { [weak self] in
            self?.pollOnce()
        }
        timer.resume()
        self.timer = timer

        DispatchQueue.main.async { [weak self] in
            self?.positionTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
                self?.refreshDisplayedPosition()
            }
        }
    }

    func stop() {
        timer?.cancel()
        timer = nil
        positionTimer?.invalidate()
        positionTimer = nil
    }

    func togglePlayPause() {
        pollQueue.async { [weak self] in
            guard let self, let selected = self.latestEvaluation.selected else { return }
            self.source.setPlaying(!selected.playing, player: selected.player)
            self.pollOnce()
        }
    }

    func seek(toPositionMs positionMs: Double) {
        pollQueue.async { [weak self] in
            guard let self, let selected = self.latestEvaluation.selected else { return }
            self.source.seek(player: selected.player, positionMs: positionMs)
            self.pollOnce()
        }
    }

    /// Runs one poll on the caller. Tests call this with a fake source.
    func pollOnce() {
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

        var artworkImage: NSImage?
        var artworkChanged = false
        if let selected = next.selected {
            if lastArtworkTrackId != selected.trackId {
                lastArtworkTrackId = selected.trackId
                if let data = source.loadArtwork(for: selected) {
                    artworkImage = NSImage(data: data)
                }
                artworkChanged = true
            }
        } else if lastArtworkTrackId != nil {
            lastArtworkTrackId = nil
            artworkChanged = true
        }

        let publishArtwork = artworkChanged
        let image = artworkImage
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.evaluation = next
            if publishArtwork {
                self.artwork = image
            }
            self.refreshDisplayedPosition()
        }
    }

    private func refreshDisplayedPosition() {
        guard let selected = evaluation.selected else {
            displayedPositionMs = 0
            return
        }
        let elapsedMs = (DispatchTime.now().uptimeNanoseconds &- lastPollUptimeNs) / 1_000_000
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
