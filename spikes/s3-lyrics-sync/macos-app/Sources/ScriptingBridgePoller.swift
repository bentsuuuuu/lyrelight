import AppKit
import Carbon
import Foundation
import ScriptingBridge

// MARK: - ScriptingBridge Objective-C Protocols (no sdef/sdp header codegen needed)

@objc protocol SpotifyTrack {
    @objc optional var name: String { get }
    @objc optional var artist: String { get }
    @objc optional var album: String { get }
    /// Spotify reports track duration in milliseconds.
    @objc optional var duration: Int { get }
    @objc optional var id: String { get }
}

@objc protocol SpotifyApplication {
    @objc optional var currentTrack: SpotifyTrack { get }
    /// Spotify reports playerPosition in seconds.
    @objc optional var playerPosition: Double { get }
    /// FourCharCode: kPSP (playing), kPSp (paused), kPSS (stopped).
    @objc optional var playerState: Int { get }
    @objc optional var isRunning: Bool { get }
}

@objc protocol MusicTrack {
    @objc optional var name: String { get }
    @objc optional var artist: String { get }
    @objc optional var album: String { get }
    /// Music.app reports duration in seconds.
    @objc optional var duration: Double { get }
    @objc optional var persistentID: String { get }
}

@objc protocol MusicApplication {
    @objc optional var currentTrack: MusicTrack { get }
    /// Music.app reports playerPosition in seconds.
    @objc optional var playerPosition: Double { get }
    /// FourCharCode: kPSP (playing), kPSp (paused), kPSS (stopped).
    @objc optional var playerState: Int { get }
    @objc optional var isRunning: Bool { get }
}

extension SBApplication: SpotifyApplication {}
extension SBApplication: MusicApplication {}

enum PlayerKind: String, CaseIterable {
    case spotify = "com.spotify.client"
    case music = "com.apple.Music"

    var displayName: String {
        switch self {
        case .spotify: return "Spotify"
        case .music: return "Music.app"
        }
    }
}

struct NowPlayingSample: Equatable {
    let player: PlayerKind
    let trackId: String
    let artist: String
    let title: String
    let album: String?
    let durationMs: UInt64?
    let positionMs: Double
    let isPlaying: Bool
    /// Midpoint monotonic timestamp `(ipcStart + ipcEnd) / 2` to halve AppleEvent RTT bias.
    let observedMonotonicNs: UInt64
    let ipcLatencyUs: UInt64
}

struct PlayerProbeStatus {
    let player: PlayerKind
    let isRunning: Bool
    let automationStatus: OSStatus
    let automationDescription: String
    let ipcLatencyUs: UInt64?
    let sampleSummary: String
}

final class ScriptingBridgePoller {
    // FourCharCodes used by both Spotify.app and Music.app:
    // 'kPSP' = 0x6b505350 (playing), 'kPSp' = 0x6b505370 (paused), 'kPSS' = 0x6b505353 (stopped)
    private static let statePlaying: Int = 0x6B50_5350
    private static let statePaused: Int = 0x6B50_5370

    private var cachedSpotify: SBApplication?
    private var cachedMusic: SBApplication?
    private var promptedPlayers: Set<PlayerKind> = []
    private var pendingPrompts: Set<PlayerKind> = []
    private var lastPermission: [PlayerKind: OSStatus] = [:]
    var onPermissionChange: ((PlayerKind, OSStatus) -> Void)?
    var onPromptStarted: ((PlayerKind) -> Void)?

    static func isRunning(_ player: PlayerKind) -> Bool {
        !NSRunningApplication.runningApplications(withBundleIdentifier: player.rawValue).isEmpty
    }

    /// Checks macOS Automation TCC permission for a target bundle ID.
    /// Set `askUserIfNeeded: false` in headless/automated probes to avoid blocking on a TCC modal.
    static func checkAutomationPermission(for player: PlayerKind, askUserIfNeeded: Bool) -> OSStatus {
        guard let targetDesc = NSAppleEventDescriptor(bundleIdentifier: player.rawValue).aeDesc else {
            return OSStatus(paramErr)
        }
        return AEDeterminePermissionToAutomateTarget(
            targetDesc,
            typeWildCard,
            typeWildCard,
            askUserIfNeeded
        )
    }

    static func describeOSStatus(_ status: OSStatus) -> String {
        switch status {
        case noErr:
            return "noErr (0: authorized)"
        case OSStatus(-600):
            return "procNotFound (-600: app not running)"
        case OSStatus(-1743):
            return "errAEEventNotPermitted (-1743: Automation denied)"
        case OSStatus(-1744):
            return "errAEEventWouldRequireUserConsent (-1744: needs HITL prompt)"
        default:
            return "OSStatus(\(status))"
        }
    }

    func probeAll(askUserIfNeeded: Bool = false) -> [PlayerProbeStatus] {
        PlayerKind.allCases.map { player in
            let running = Self.isRunning(player)
            let perm = Self.checkAutomationPermission(for: player, askUserIfNeeded: askUserIfNeeded)
            let desc = Self.describeOSStatus(perm)
            guard running else {
                return PlayerProbeStatus(
                    player: player,
                    isRunning: false,
                    automationStatus: perm,
                    automationDescription: desc,
                    ipcLatencyUs: nil,
                    sampleSummary: "not running (skipped SBApplication messaging to avoid auto-launch)"
                )
            }
            if perm != noErr {
                return PlayerProbeStatus(
                    player: player,
                    isRunning: true,
                    automationStatus: perm,
                    automationDescription: desc,
                    ipcLatencyUs: nil,
                    sampleSummary: "running, awaiting Automation TCC grant"
                )
            }

            let t0 = DispatchTime.now().uptimeNanoseconds
            let sample = poll(player: player)
            let t1 = DispatchTime.now().uptimeNanoseconds
            let elapsedUs = (t1 >= t0) ? (t1 - t0) / 1_000 : 0

            if let s = sample {
                return PlayerProbeStatus(
                    player: player,
                    isRunning: true,
                    automationStatus: perm,
                    automationDescription: desc,
                    ipcLatencyUs: s.ipcLatencyUs,
                    sampleSummary: "playing=\(s.isPlaying) track=\"\(s.artist) - \(s.title)\" pos=\(String(format: "%.2f", s.positionMs / 1000.0))s"
                )
            } else {
                return PlayerProbeStatus(
                    player: player,
                    isRunning: true,
                    automationStatus: perm,
                    automationDescription: desc,
                    ipcLatencyUs: elapsedUs,
                    sampleSummary: "running, no active track (stopped or empty queue)"
                )
            }
        }
    }

    /// Poll whichever supported player is actively playing (or paused with a loaded track).
    /// Prefers an actively playing player; checks Spotify then Music.app.
    /// With `promptForAutomation`, each player gets the Automation TCC prompt once, the first time it is seen running,
    /// so a player launched after the spike starts still gets prompted.
    /// The prompting call blocks until the user answers, and TCC also blocks non-prompting checks for that
    /// target while the prompt is open, so the prompt runs off the main thread and the player is skipped
    /// until it returns. Must be called on the main thread.
    func pollActivePlayer(promptForAutomation: Bool = false) -> NowPlayingSample? {
        var pausedFallback: NowPlayingSample?
        for player in PlayerKind.allCases {
            guard Self.isRunning(player) else { continue }
            if promptForAutomation && !promptedPlayers.contains(player) {
                promptedPlayers.insert(player)
                pendingPrompts.insert(player)
                onPromptStarted?(player)
                DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                    let status = Self.checkAutomationPermission(for: player, askUserIfNeeded: true)
                    DispatchQueue.main.async {
                        self?.pendingPrompts.remove(player)
                        self?.recordPermission(status, for: player)
                    }
                }
            }
            guard !pendingPrompts.contains(player) else { continue }
            let perm = Self.checkAutomationPermission(for: player, askUserIfNeeded: false)
            recordPermission(perm, for: player)
            guard perm == noErr else { continue }
            if let sample = poll(player: player) {
                if sample.isPlaying {
                    return sample
                }
                if pausedFallback == nil {
                    pausedFallback = sample
                }
            }
        }
        return pausedFallback
    }

    private func recordPermission(_ status: OSStatus, for player: PlayerKind) {
        guard lastPermission[player] != status else { return }
        lastPermission[player] = status
        onPermissionChange?(player, status)
    }

    func poll(player: PlayerKind) -> NowPlayingSample? {
        guard Self.isRunning(player) else { return nil }
        switch player {
        case .spotify:
            return pollSpotify()
        case .music:
            return pollMusic()
        }
    }

    private func pollSpotify() -> NowPlayingSample? {
        if cachedSpotify == nil {
            cachedSpotify = SBApplication(bundleIdentifier: PlayerKind.spotify.rawValue)
        }
        guard let app = cachedSpotify else { return nil }
        let spotify = app as SpotifyApplication

        let tStart = DispatchTime.now().uptimeNanoseconds
        guard let state = spotify.playerState,
              state == Self.statePlaying || state == Self.statePaused,
              let track = spotify.currentTrack,
              let title = track.name, !title.isEmpty,
              let artist = track.artist
        else {
            return nil
        }
        let posSec = spotify.playerPosition ?? 0.0
        let durMs = track.duration.flatMap { $0 > 0 ? UInt64($0) : nil }
        let album = track.album
        let trackId = track.id ?? "\(artist)|\(title)"
        let tEnd = DispatchTime.now().uptimeNanoseconds

        let midpointNs = tStart + (tEnd >= tStart ? (tEnd - tStart) / 2 : 0)
        let ipcUs = (tEnd >= tStart) ? (tEnd - tStart) / 1_000 : 0

        return NowPlayingSample(
            player: .spotify,
            trackId: trackId,
            artist: artist,
            title: title,
            album: album,
            durationMs: durMs,
            positionMs: max(0.0, posSec * 1000.0),
            isPlaying: state == Self.statePlaying,
            observedMonotonicNs: midpointNs,
            ipcLatencyUs: ipcUs
        )
    }

    private func pollMusic() -> NowPlayingSample? {
        if cachedMusic == nil {
            cachedMusic = SBApplication(bundleIdentifier: PlayerKind.music.rawValue)
        }
        guard let app = cachedMusic else { return nil }
        let music = app as MusicApplication

        let tStart = DispatchTime.now().uptimeNanoseconds
        guard let state = music.playerState,
              state == Self.statePlaying || state == Self.statePaused,
              let track = music.currentTrack,
              let title = track.name, !title.isEmpty,
              let artist = track.artist
        else {
            return nil
        }
        let posSec = music.playerPosition ?? 0.0
        let durMs = track.duration.flatMap { $0 > 0 ? UInt64(($0 * 1000.0).rounded()) : nil }
        let album = track.album
        let trackId = track.persistentID ?? "\(artist)|\(title)"
        let tEnd = DispatchTime.now().uptimeNanoseconds

        let midpointNs = tStart + (tEnd >= tStart ? (tEnd - tStart) / 2 : 0)
        let ipcUs = (tEnd >= tStart) ? (tEnd - tStart) / 1_000 : 0

        return NowPlayingSample(
            player: .music,
            trackId: trackId,
            artist: artist,
            title: title,
            album: album,
            durationMs: durMs,
            positionMs: max(0.0, posSec * 1000.0),
            isPlaying: state == Self.statePlaying,
            observedMonotonicNs: midpointNs,
            ipcLatencyUs: ipcUs
        )
    }
}
