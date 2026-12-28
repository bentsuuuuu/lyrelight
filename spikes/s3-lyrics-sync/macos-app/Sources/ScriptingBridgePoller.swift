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
    /// Midpoint of the `playerPosition` Apple Event alone, so the other property reads don't bias the timestamp.
    let observedMonotonicNs: UInt64
    /// Whole poll: state, position, track id, plus metadata when the track changed.
    let ipcLatencyUs: UInt64
    let positionIpcUs: UInt64
}

private struct TrackMeta {
    let id: String
    let artist: String
    let title: String
    let album: String?
    let durationMs: UInt64?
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
    /// Players whose TCC pre-check timed out; they are polled directly and the Apple Event itself triggers consent.
    private var directPollPlayers: Set<PlayerKind> = []
    private var lastPermission: [PlayerKind: OSStatus] = [:]
    /// Each property read is its own Apple Event (~7 ms to Spotify on an M2), so metadata is re-read only on track change.
    private var trackMeta: [PlayerKind: TrackMeta] = [:]
    /// Callbacks are delivered on the main queue.
    var onPermissionChange: ((PlayerKind, OSStatus) -> Void)?
    var onPromptStarted: ((PlayerKind) -> Void)?
    var onPermissionCheckTimedOut: ((PlayerKind) -> Void)?

    static let permissionCheckTimeout: TimeInterval = 2
    static let consentPromptTimeout: TimeInterval = 120
    /// SBApplication.timeout is in ticks (1/60 s); the default (~2 min) would stall polling on a wedged player.
    static let appleEventTimeoutTicks = 5 * 60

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

    /// AEDeterminePermissionToAutomateTarget can block indefinitely even with `askUserIfNeeded: false`
    /// (seen on an M2 Mac mini), so the call runs on its own thread and is abandoned after `timeout`.
    /// Returns nil on timeout; the abandoned thread is leaked.
    static func checkAutomationPermission(for player: PlayerKind, askUserIfNeeded: Bool, timeout: TimeInterval) -> OSStatus? {
        let done = DispatchSemaphore(value: 0)
        let result = StatusBox()
        DispatchQueue.global(qos: .userInitiated).async {
            result.set(checkAutomationPermission(for: player, askUserIfNeeded: askUserIfNeeded))
            done.signal()
        }
        guard done.wait(timeout: .now() + timeout) == .success else { return nil }
        return result.get()
    }

    private final class StatusBox: @unchecked Sendable {
        private let lock = NSLock()
        private var value: OSStatus = noErr
        func set(_ v: OSStatus) { lock.lock(); value = v; lock.unlock() }
        func get() -> OSStatus { lock.lock(); defer { lock.unlock() }; return value }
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

    /// Blocks for up to `permissionCheckTimeout` + one Apple Event timeout per player; prefer calling off the main thread.
    func probeAll(askUserIfNeeded: Bool = false) -> [PlayerProbeStatus] {
        PlayerKind.allCases.map { player in
            guard Self.isRunning(player) else {
                return PlayerProbeStatus(
                    player: player,
                    isRunning: false,
                    automationStatus: OSStatus(procNotFound),
                    automationDescription: Self.describeOSStatus(OSStatus(procNotFound)),
                    ipcLatencyUs: nil,
                    sampleSummary: "not running (skipped TCC check and SBApplication messaging to avoid auto-launch)"
                )
            }
            var checked = Self.checkAutomationPermission(for: player, askUserIfNeeded: false, timeout: Self.permissionCheckTimeout)
            if askUserIfNeeded, checked == OSStatus(errAEEventWouldRequireUserConsent) {
                checked = Self.checkAutomationPermission(for: player, askUserIfNeeded: true, timeout: Self.consentPromptTimeout)
            }
            guard let perm = checked else {
                self.directPollPlayers.insert(player)
                self.notify { $0.onPermissionCheckTimedOut?(player) }
                return PlayerProbeStatus(
                    player: player,
                    isRunning: true,
                    automationStatus: OSStatus(errAETimeout),
                    automationDescription: "timed out after \(Self.permissionCheckTimeout) s (AEDeterminePermissionToAutomateTarget blocked)",
                    ipcLatencyUs: nil,
                    sampleSummary: "running, TCC pre-check hung; live mode falls back to direct polling"
                )
            }
            let desc = Self.describeOSStatus(perm)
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
    /// Blocks while a consent prompt is open and for up to the TCC/Apple Event timeouts, so call it only from
    /// one serial background queue, never the main thread.
    func pollActivePlayer(promptForAutomation: Bool = false) -> NowPlayingSample? {
        var pausedFallback: NowPlayingSample?
        for player in PlayerKind.allCases {
            guard Self.isRunning(player) else { continue }
            if !directPollPlayers.contains(player) {
                var checked = Self.checkAutomationPermission(for: player, askUserIfNeeded: false, timeout: Self.permissionCheckTimeout)
                if promptForAutomation, checked == OSStatus(errAEEventWouldRequireUserConsent), !promptedPlayers.contains(player) {
                    promptedPlayers.insert(player)
                    notify { $0.onPromptStarted?(player) }
                    checked = Self.checkAutomationPermission(for: player, askUserIfNeeded: true, timeout: Self.consentPromptTimeout)
                }
                if let perm = checked {
                    recordPermission(perm, for: player)
                    guard perm == noErr else { continue }
                } else {
                    directPollPlayers.insert(player)
                    notify { $0.onPermissionCheckTimedOut?(player) }
                }
            }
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
        notify { $0.onPermissionChange?(player, status) }
    }

    private func notify(_ body: @escaping (ScriptingBridgePoller) -> Void) {
        DispatchQueue.main.async { [weak self] in
            if let self { body(self) }
        }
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
            cachedSpotify?.timeout = Self.appleEventTimeoutTicks
        }
        guard let app = cachedSpotify else { return nil }
        let spotify = app as SpotifyApplication
        return sample(
            player: .spotify,
            playerState: { spotify.playerState },
            playerPositionSec: { spotify.playerPosition },
            trackId: { spotify.currentTrack?.id },
            readMeta: { id in
                guard let track = spotify.currentTrack,
                      let title = track.name, !title.isEmpty,
                      let artist = track.artist
                else { return nil }
                let durMs = track.duration.flatMap { $0 > 0 ? UInt64($0) : nil }
                return TrackMeta(id: id, artist: artist, title: title, album: track.album, durationMs: durMs)
            }
        )
    }

    private func pollMusic() -> NowPlayingSample? {
        if cachedMusic == nil {
            cachedMusic = SBApplication(bundleIdentifier: PlayerKind.music.rawValue)
            cachedMusic?.timeout = Self.appleEventTimeoutTicks
        }
        guard let app = cachedMusic else { return nil }
        let music = app as MusicApplication
        return sample(
            player: .music,
            playerState: { music.playerState },
            playerPositionSec: { music.playerPosition },
            trackId: { music.currentTrack?.persistentID },
            readMeta: { id in
                guard let track = music.currentTrack,
                      let title = track.name, !title.isEmpty,
                      let artist = track.artist
                else { return nil }
                let durMs = track.duration.flatMap { $0 > 0 ? UInt64(($0 * 1000.0).rounded()) : nil }
                return TrackMeta(id: id, artist: artist, title: title, album: track.album, durationMs: durMs)
            }
        )
    }

    private func sample(
        player: PlayerKind,
        playerState: () -> Int?,
        playerPositionSec: () -> Double?,
        trackId: () -> String?,
        readMeta: (String) -> TrackMeta?
    ) -> NowPlayingSample? {
        let tStart = DispatchTime.now().uptimeNanoseconds
        guard let state = playerState(), state == Self.statePlaying || state == Self.statePaused else {
            return nil
        }
        let posStart = DispatchTime.now().uptimeNanoseconds
        let posSec = playerPositionSec() ?? 0.0
        let posEnd = DispatchTime.now().uptimeNanoseconds
        guard let id = trackId(), !id.isEmpty else { return nil }
        let meta: TrackMeta
        if let cached = trackMeta[player], cached.id == id {
            meta = cached
        } else {
            guard let fresh = readMeta(id) else { return nil }
            trackMeta[player] = fresh
            meta = fresh
        }
        let tEnd = DispatchTime.now().uptimeNanoseconds

        return NowPlayingSample(
            player: player,
            trackId: meta.id,
            artist: meta.artist,
            title: meta.title,
            album: meta.album,
            durationMs: meta.durationMs,
            positionMs: max(0.0, posSec * 1000.0),
            isPlaying: state == Self.statePlaying,
            observedMonotonicNs: posStart + (posEnd - posStart) / 2,
            ipcLatencyUs: (tEnd - tStart) / 1_000,
            positionIpcUs: (posEnd - posStart) / 1_000
        )
    }
}
