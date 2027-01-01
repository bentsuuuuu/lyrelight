import XCTest
@testable import Lyrelight

/// The test target also compiles UniFFI Swift, so FFI types are named through
/// the app module to match `PlayerSource`.
private typealias PlayerObservation = Lyrelight.PlayerObservation
private typealias TrackSnapshot = Lyrelight.TrackSnapshot
private typealias PlayerId = Lyrelight.PlayerId

final class FakePlayerSource: PlayerSource, @unchecked Sendable {
    var observations: [PlayerObservation]
    var artwork: Data?
    var lastSetPlaying: Bool?
    var lastSeekMs: Double?

    init(observations: [PlayerObservation], artwork: Data? = nil) {
        self.observations = observations
        self.artwork = artwork
    }

    func observePlayers(promptForAutomation: Bool) -> [PlayerObservation] {
        observations
    }

    func loadArtwork(for snapshot: TrackSnapshot) -> Data? {
        artwork
    }

    func setPlaying(_ playing: Bool, player: PlayerId) {
        lastSetPlaying = playing
    }

    func seek(player: PlayerId, positionMs: Double) {
        lastSeekMs = positionMs
    }
}

@MainActor
final class NowPlayingTests: XCTestCase {
    func testPollIntervalExportedFromCoreIs500Ms() {
        XCTAssertEqual(Lyrelight.playbackPollIntervalMs(), 500)
    }

    func testAutomationCheckInvokesDetermineOffTheMainThread() {
        let sawMain = BoolBox()
        let status = AutomationPermissionProbe.check(
            bundleIdentifier: "com.spotify.client",
            askUserIfNeeded: false,
            timeout: 2,
            determine: { _, _ in
                sawMain.value = Thread.isMainThread
                return noErr
            }
        )
        XCTAssertEqual(status, noErr)
        XCTAssertEqual(sawMain.value, false)
    }

    func testControllerPublishesSpotifyTrackArtworkAndChecklist() {
        let track = TrackSnapshot(
            player: .spotify,
            trackId: "sp-1",
            title: "Yellow",
            artist: "Coldplay",
            album: "Parachutes",
            durationMs: 266_000,
            positionMs: 12_000,
            playing: true
        )
        let png = Data([
            137, 80, 78, 71, 13, 10, 26, 10, 0, 0, 0, 13, 73, 72, 68, 82,
            0, 0, 0, 1, 0, 0, 0, 1, 8, 2, 0, 0, 0, 144, 119, 83, 222,
            0, 0, 0, 12, 73, 68, 65, 84, 120, 156, 99, 248, 207, 192, 0, 0,
            3, 1, 1, 0, 201, 254, 146, 239, 0, 0, 0, 0, 73, 69, 78, 68,
            174, 66, 96, 130,
        ])
        let source = FakePlayerSource(
            observations: [
                PlayerObservation(player: .spotify, running: true, automation: .allowed, snapshot: track),
                PlayerObservation(player: .music, running: false, automation: .unknown, snapshot: nil),
            ],
            artwork: png
        )
        let controller = NowPlayingController(source: source)
        controller.pollOnce()
        XCTAssertEqual(controller.evaluation.selected?.title, "Yellow")
        XCTAssertEqual(controller.evaluation.selected?.artist, "Coldplay")
        XCTAssertEqual(controller.evaluation.selected?.album, "Parachutes")
        XCTAssertEqual(controller.evaluation.selected?.durationMs, 266_000)
        XCTAssertEqual(controller.evaluation.checklist.currentTrack.tone, .green)
        XCTAssertTrue(controller.evaluation.lyricsModuleAllowed)
        XCTAssertNotNil(controller.artwork)
    }

    func testDeniedAutomationTurnsChecklistRedAndKeepsLyricsOff() {
        let source = FakePlayerSource(
            observations: [
                PlayerObservation(player: .spotify, running: true, automation: .denied, snapshot: nil),
                PlayerObservation(player: .music, running: false, automation: .unknown, snapshot: nil),
            ]
        )
        let controller = NowPlayingController(source: source)
        controller.pollOnce()
        XCTAssertNil(controller.evaluation.selected)
        XCTAssertEqual(controller.evaluation.checklist.automation.tone, .red)
        XCTAssertFalse(controller.evaluation.lyricsModuleAllowed)
        XCTAssertTrue(controller.evaluation.glowModuleAllowed)
        XCTAssertTrue(controller.evaluation.checklist.automation.fixInSystemSettings)
    }

    func testMissingPlayersAreNamedOnTheChecklist() {
        let source = FakePlayerSource(
            observations: [
                PlayerObservation(player: .spotify, running: false, automation: .unknown, snapshot: nil),
                PlayerObservation(player: .music, running: false, automation: .unknown, snapshot: nil),
            ]
        )
        let controller = NowPlayingController(source: source)
        controller.pollOnce()
        XCTAssertTrue(controller.evaluation.checklist.player.detail.contains("Spotify"))
        XCTAssertTrue(controller.evaluation.checklist.player.detail.contains("Music.app"))
        XCTAssertEqual(controller.evaluation.checklist.player.tone, .red)
    }

    func testPauseAndSeekReachThePlayerSource() {
        let track = TrackSnapshot(
            player: .music,
            trackId: "mu-1",
            title: "Clair de Lune",
            artist: "Debussy",
            album: "Suite bergamasque",
            durationMs: 300_000,
            positionMs: 4_000,
            playing: true
        )
        let source = FakePlayerSource(
            observations: [
                PlayerObservation(player: .spotify, running: false, automation: .unknown, snapshot: nil),
                PlayerObservation(player: .music, running: true, automation: .allowed, snapshot: track),
            ]
        )
        let controller = NowPlayingController(source: source)
        controller.pollOnce()
        controller.togglePlayPause()
        waitForPoll()
        XCTAssertEqual(source.lastSetPlaying, false)
        controller.seek(toPositionMs: 120_000)
        waitForPoll()
        XCTAssertEqual(source.lastSeekMs, 120_000)
    }

    private func waitForPoll() {
        let done = expectation(description: "poll queue")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { done.fulfill() }
        wait(for: [done], timeout: 1)
    }
}

private final class BoolBox: @unchecked Sendable {
    var value: Bool?
}
