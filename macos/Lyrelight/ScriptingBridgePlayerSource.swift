import AppKit
import Foundation
import ScriptingBridge

// MARK: - ScriptingBridge protocols (hand-written; no sdef codegen)

@objc protocol SpotifyTrack {
    @objc optional var name: String { get }
    @objc optional var artist: String { get }
    @objc optional var album: String { get }
    /// Spotify's scripting dictionary reports duration in milliseconds.
    @objc optional var duration: Int { get }
    @objc optional var id: String { get }
    @objc optional var artworkUrl: String { get }
}

@objc protocol SpotifyApplication {
    @objc optional var currentTrack: SpotifyTrack { get }
    @objc optional var playerPosition: Double { get }
    @objc optional var playerState: Int { get }
    @objc optional func playpause()
    @objc optional func play()
    @objc optional func pause()
    @objc optional func setPlayerPosition(_ playerPosition: Double)
}

@objc protocol MusicTrack {
    @objc optional var name: String { get }
    @objc optional var artist: String { get }
    @objc optional var album: String { get }
    /// Music.app reports duration in seconds.
    @objc optional var duration: Double { get }
    @objc optional var persistentID: String { get }
    @objc optional func artworks() -> SBElementArray
}

@objc protocol MusicApplication {
    @objc optional var currentTrack: MusicTrack { get }
    @objc optional var playerPosition: Double { get }
    @objc optional var playerState: Int { get }
    @objc optional func playpause()
    @objc optional func play()
    @objc optional func pause()
    @objc optional func setPlayerPosition(_ playerPosition: Double)
}

extension SBApplication: SpotifyApplication {}
extension SBApplication: MusicApplication {}
extension SBObject: SpotifyTrack {}
extension SBObject: MusicTrack {}

/// Observes Spotify and Music.app. All Apple Events stay on the caller's queue,
/// which `NowPlayingController` keeps off the main thread.
final class ScriptingBridgePlayerSource: PlayerSource, @unchecked Sendable {
    private static let statePlaying = 0x6B50_5350 // 'kPSP'
    private static let statePaused = 0x6B50_5370 // 'kPSp'
    /// SBApplication.timeout is in ticks (1/60 s).
    private static let appleEventTimeoutTicks = 5 * 60

    private var cachedSpotify: SBApplication?
    private var cachedMusic: SBApplication?
    private var prompted: Set<SupportedPlayer> = []
    private var directPoll: Set<SupportedPlayer> = []
    private var lastMeta: [SupportedPlayer: TrackSnapshot] = [:]
    private let artworkSession: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 2
        config.timeoutIntervalForResource = 2
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: config)
    }()

    static func isRunning(_ player: SupportedPlayer) -> Bool {
        !NSRunningApplication.runningApplications(withBundleIdentifier: player.rawValue).isEmpty
    }

    func observePlayers(promptForAutomation: Bool) -> [PlayerObservation] {
        SupportedPlayer.allCases.map { observe(player: $0, promptForAutomation: promptForAutomation) }
    }

    func loadArtwork(for snapshot: TrackSnapshot) -> Data? {
        switch snapshot.player {
        case .spotify:
            return loadSpotifyArtwork()
        case .music:
            return loadMusicArtwork()
        }
    }

    func setPlaying(_ playing: Bool, player: PlayerId) {
        let supported = SupportedPlayer.from(player)
        guard Self.isRunning(supported) else { return }
        switch supported {
        case .spotify:
            let app = spotifyApp() as SpotifyApplication
            if playing { app.play?() } else { app.pause?() }
        case .music:
            let app = musicApp() as MusicApplication
            if playing { app.play?() } else { app.pause?() }
        }
    }

    func seek(player: PlayerId, positionMs: Double) {
        let supported = SupportedPlayer.from(player)
        guard Self.isRunning(supported) else { return }
        let seconds = max(0, positionMs / 1000.0)
        switch supported {
        case .spotify:
            (spotifyApp() as SpotifyApplication).setPlayerPosition?(seconds)
        case .music:
            (musicApp() as MusicApplication).setPlayerPosition?(seconds)
        }
    }

    func readPlaybackClock(player: PlayerId) -> (positionMs: Double, playing: Bool)? {
        let supported = SupportedPlayer.from(player)
        guard Self.isRunning(supported) else { return nil }
        switch supported {
        case .spotify:
            let app = spotifyApp() as SpotifyApplication
            let position = (app.playerPosition ?? 0) * 1000.0
            let playing = app.playerState == Self.statePlaying
            return (position, playing)
        case .music:
            let app = musicApp() as MusicApplication
            let position = (app.playerPosition ?? 0) * 1000.0
            let playing = app.playerState == Self.statePlaying
            return (position, playing)
        }
    }

    private func observe(player: SupportedPlayer, promptForAutomation: Bool) -> PlayerObservation {
        guard Self.isRunning(player) else {
            lastMeta[player] = nil
            return PlayerObservation(
                player: player.playerId,
                running: false,
                automation: .unknown,
                snapshot: nil
            )
        }

        var automation = AutomationPermission.unknown
        if !directPoll.contains(player) {
            var checked = AutomationPermissionProbe.check(
                bundleIdentifier: player.rawValue,
                askUserIfNeeded: false,
                timeout: AutomationPermissionProbe.checkTimeout
            )
            if promptForAutomation,
               checked == OSStatus(-1744),
               !prompted.contains(player)
            {
                prompted.insert(player)
                checked = AutomationPermissionProbe.check(
                    bundleIdentifier: player.rawValue,
                    askUserIfNeeded: true,
                    timeout: AutomationPermissionProbe.promptTimeout
                )
            }
            if let status = checked {
                automation = AutomationPermissionProbe.permission(from: status)
                if automation == .denied {
                    return PlayerObservation(
                        player: player.playerId,
                        running: true,
                        automation: .denied,
                        snapshot: nil
                    )
                }
                if automation == .notDetermined {
                    return PlayerObservation(
                        player: player.playerId,
                        running: true,
                        automation: .notDetermined,
                        snapshot: nil
                    )
                }
            } else {
                // Timed-out TCC check: poll directly so the first Apple Event can raise consent.
                directPoll.insert(player)
                automation = .unknown
            }
        }

        let snapshot = poll(player: player)
        if snapshot != nil, automation == .unknown {
            automation = .allowed
        }
        return PlayerObservation(
            player: player.playerId,
            running: true,
            automation: automation,
            snapshot: snapshot
        )
    }

    private func poll(player: SupportedPlayer) -> TrackSnapshot? {
        switch player {
        case .spotify:
            return pollSpotify()
        case .music:
            return pollMusic()
        }
    }

    private func pollSpotify() -> TrackSnapshot? {
        let spotify = spotifyApp() as SpotifyApplication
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
                // Spotify duration is milliseconds in the scripting dictionary.
                let durationMs = track.duration.flatMap { $0 > 0 ? UInt64($0) : nil }
                return TrackSnapshot(
                    player: .spotify,
                    trackId: id,
                    title: title,
                    artist: artist,
                    album: track.album,
                    durationMs: durationMs,
                    positionMs: 0,
                    playing: false
                )
            }
        )
    }

    private func pollMusic() -> TrackSnapshot? {
        let music = musicApp() as MusicApplication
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
                let durationMs = track.duration.flatMap { $0 > 0 ? UInt64(($0 * 1000.0).rounded()) : nil }
                return TrackSnapshot(
                    player: .music,
                    trackId: id,
                    title: title,
                    artist: artist,
                    album: track.album,
                    durationMs: durationMs,
                    positionMs: 0,
                    playing: false
                )
            }
        )
    }

    private func sample(
        player: SupportedPlayer,
        playerState: () -> Int?,
        playerPositionSec: () -> Double?,
        trackId: () -> String?,
        readMeta: (String) -> TrackSnapshot?
    ) -> TrackSnapshot? {
        guard let state = playerState(),
              state == Self.statePlaying || state == Self.statePaused
        else {
            lastMeta[player] = nil
            return nil
        }
        let positionMs = max(0.0, (playerPositionSec() ?? 0.0) * 1000.0)
        guard let id = trackId(), !id.isEmpty else { return nil }
        let meta: TrackSnapshot
        if let cached = lastMeta[player], cached.trackId == id {
            meta = cached
        } else {
            guard let fresh = readMeta(id) else { return nil }
            lastMeta[player] = fresh
            meta = fresh
        }
        return TrackSnapshot(
            player: meta.player,
            trackId: meta.trackId,
            title: meta.title,
            artist: meta.artist,
            album: meta.album,
            durationMs: meta.durationMs,
            positionMs: positionMs,
            playing: state == Self.statePlaying
        )
    }

    private func spotifyApp() -> SBApplication {
        if cachedSpotify == nil {
            cachedSpotify = SBApplication(bundleIdentifier: SupportedPlayer.spotify.rawValue)
            cachedSpotify?.timeout = Self.appleEventTimeoutTicks
        }
        return cachedSpotify!
    }

    private func musicApp() -> SBApplication {
        if cachedMusic == nil {
            cachedMusic = SBApplication(bundleIdentifier: SupportedPlayer.music.rawValue)
            cachedMusic?.timeout = Self.appleEventTimeoutTicks
        }
        return cachedMusic!
    }

    private func loadSpotifyArtwork() -> Data? {
        guard Self.isRunning(.spotify) else { return nil }
        let spotify = spotifyApp() as SpotifyApplication
        guard let urlString = spotify.currentTrack?.artworkUrl,
              let url = URL(string: urlString)
        else { return nil }
        let box = DataBox()
        let done = DispatchSemaphore(value: 0)
        let task = artworkSession.dataTask(with: url) { data, _, _ in
            box.value = data
            done.signal()
        }
        task.resume()
        _ = done.wait(timeout: .now() + 2)
        return box.value
    }

    private func loadMusicArtwork() -> Data? {
        guard Self.isRunning(.music) else { return nil }
        let music = musicApp() as MusicApplication
        guard let track = music.currentTrack as? SBObject,
              let artworks = (track as MusicTrack).artworks?(),
              artworks.count > 0,
              let artwork = artworks.object(at: 0) as? SBObject
        else { return nil }
        // rawData comes back as an unevaluated SBObject; get() yields the descriptor.
        let reference = artwork.value(forKey: "rawData")
        let evaluated = (reference as? SBObject)?.get() ?? reference
        if let descriptor = evaluated as? NSAppleEventDescriptor {
            return descriptor.data
        }
        return evaluated as? Data
    }

    private final class DataBox: @unchecked Sendable {
        var value: Data?
    }
}
