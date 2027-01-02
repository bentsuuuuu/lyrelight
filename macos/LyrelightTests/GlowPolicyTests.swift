import XCTest
@testable import Lyrelight

final class GlowPolicyTests: XCTestCase {
    func testDefaultGlowStyleIsG1() {
        XCTAssertEqual(defaultGlowSettings().style, .g1Pulse)
        XCTAssertEqual(glowShaderId(settings: defaultGlowSettings()), 0)
    }

    func testReduceMotionForcesStaticG1() {
        var settings = defaultGlowSettings()
        settings.style = .g8Aurora
        settings.reduceMotion = true
        XCTAssertEqual(glowShaderId(settings: settings), 4)
        XCTAssertEqual(visualDriveBeat(settings: settings, envelope: 0.9, loudness: 0.8, timeS: 1), 0.28, accuracy: 0.0001)
    }

    func testG1BeatDriveFollowsEnvelopeNotWallClock() {
        let settings = defaultGlowSettings()
        XCTAssertEqual(visualDriveBeat(settings: settings, envelope: 0.2, loudness: 0.3, timeS: 1), 0.2, accuracy: 0.0001)
        XCTAssertEqual(visualDriveBeat(settings: settings, envelope: 0.85, loudness: 0.3, timeS: 1), 0.85, accuracy: 0.0001)
        XCTAssertEqual(
            visualDriveBeat(settings: settings, envelope: 0.85, loudness: 0.3, timeS: 9),
            visualDriveBeat(settings: settings, envelope: 0.85, loudness: 0.3, timeS: 1),
            accuracy: 0.0001
        )
    }

    func testDeniedSystemAudioKeepsGlowOff() {
        XCTAssertFalse(glowModuleAllowed(permission: .denied, enabled: true))
        XCTAssertFalse(
            glowSessionShouldRun(
                enabled: true,
                permission: .denied,
                trackPlaying: true,
                automationDenied: false
            )
        )
        let row = systemAudioChecklistRow(permission: .denied)
        XCTAssertEqual(row.tone, .red)
        XCTAssertTrue(row.detail.contains("Lyrics can still run"))
    }

    func testDeniedAutomationDoesNotBlockGlow() {
        XCTAssertTrue(
            glowSessionShouldRun(
                enabled: true,
                permission: .allowed,
                trackPlaying: false,
                automationDenied: true
            )
        )
    }

    func testNoPlayingTrackStopsGlowWhenPlaybackIsObservable() {
        XCTAssertFalse(
            glowSessionShouldRun(
                enabled: true,
                permission: .allowed,
                trackPlaying: false,
                automationDenied: false
            )
        )
    }

    func testDisplayTargetsSplitBuiltinAndExternal() {
        XCTAssertTrue(displayMatchesTarget(target: .all, isBuiltin: true))
        XCTAssertTrue(displayMatchesTarget(target: .builtIn, isBuiltin: true))
        XCTAssertFalse(displayMatchesTarget(target: .builtIn, isBuiltin: false))
        XCTAssertTrue(displayMatchesTarget(target: .external, isBuiltin: false))
        XCTAssertFalse(displayMatchesTarget(target: .external, isBuiltin: true))
    }

    func testMockedNotchStaysInsideTheTopEdge() {
        let width = mockedNotchWidth(screenWidth: 1440, screenHeight: 900)
        let height = mockedNotchHeight(screenWidth: 1440, screenHeight: 900)
        XCTAssertGreaterThanOrEqual(width, 150)
        XCTAssertLessThanOrEqual(width, 204)
        XCTAssertEqual(height, 36)
    }

    func testPaletteCrossfadeStaysInTheSpecWindow() {
        XCTAssertGreaterThanOrEqual(paletteCrossfadeMs(), 600)
        XCTAssertLessThanOrEqual(paletteCrossfadeMs(), 1000)
    }

    func testSystemAudioProbeMapsTapFailureToDenied() {
        XCTAssertEqual(SystemAudioPermissionProbe.permission(fromTapStatus: -1, started: false), .denied)
        XCTAssertEqual(SystemAudioPermissionProbe.permission(fromTapStatus: noErr, started: true), .allowed)
    }

    func testTapPathDoesNotUseMicrophoneOrScreenCaptureKit() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Lyrelight")
        let files = ["ProcessTapSession.m", "ProcessTapSession.h", "GlowTapIOProc.c", "GlowTapIOProc.h", "Info.plist"]
        for name in files {
            let text = try String(contentsOf: root.appendingPathComponent(name), encoding: .utf8)
            XCTAssertFalse(text.contains("import ScreenCaptureKit"), name)
            XCTAssertFalse(text.contains("AVCaptureDevice"), name)
            XCTAssertFalse(text.contains("NSMicrophoneUsageDescription"), name)
        }
        let plist = try String(contentsOf: root.appendingPathComponent("Info.plist"), encoding: .utf8)
        XCTAssertTrue(plist.contains("NSAudioCaptureUsageDescription"))
        XCTAssertFalse(plist.contains("NSMicrophoneUsageDescription"))
    }
}
