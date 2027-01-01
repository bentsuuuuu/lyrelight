import XCTest
@testable import Lyrelight

final class LyricsTests: XCTestCase {
    func testDefaultLyricStyleIsL1() {
        XCTAssertEqual(defaultLyricStyle(), "L1")
        XCTAssertEqual(lyricsProviderTimeoutMs(), 3_000)
        XCTAssertEqual(lyricsFetchHosts(), ["lrclib.net"])
    }

    func testOverlayPanelIsClickThroughAndAboveFullscreen() {
        let panel = LyricsOverlayPanel()
        XCTAssertTrue(panel.ignoresMouseEvents)
        XCTAssertFalse(panel.isOpaque)
        XCTAssertEqual(panel.level, .screenSaver)
        XCTAssertTrue(panel.collectionBehavior.contains(.canJoinAllSpaces))
        XCTAssertTrue(panel.collectionBehavior.contains(.fullScreenAuxiliary))
        XCTAssertFalse(panel.canBecomeKey)
    }

    func testLocalFileFetchMarksLineTimedLyricsEstimated() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let local = dir.appendingPathComponent("local", isDirectory: true)
        try FileManager.default.createDirectory(at: local, withIntermediateDirectories: true)
        try "[00:01.00]Look at the stars\n[00:04.00]Shine\n".write(
            to: local.appendingPathComponent("Coldplay - Yellow.lrc"),
            atomically: true,
            encoding: .utf8
        )
        let engine = LyricsEngine(
            cachePath: dir.appendingPathComponent("cache.sqlite").path,
            localFolder: local.path
        )
        let result = engine.fetch(
            query: LyricsQuery(
                title: "Yellow",
                artist: "Coldplay",
                album: "Parachutes",
                durationMs: 266_000
            )
        )
        XCTAssertTrue(result.loaded)
        XCTAssertEqual(result.providerId, "local-lrc")
        XCTAssertTrue(result.estimated)
        let frame = engine.queryAt(positionMs: 1_200)
        XCTAssertTrue(frame.hasLyrics)
        XCTAssertGreaterThanOrEqual(frame.words.count, 3)
    }
}
