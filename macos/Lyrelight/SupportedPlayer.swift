import Foundation

/// Desktop players in this slice. MediaRemote and player lock stay out.
enum SupportedPlayer: String, CaseIterable, Sendable {
    case spotify = "com.spotify.client"
    case music = "com.apple.Music"

    var playerId: PlayerId {
        switch self {
        case .spotify: return .spotify
        case .music: return .music
        }
    }

    var displayName: String {
        switch self {
        case .spotify: return "Spotify"
        case .music: return "Music.app"
        }
    }

    static func from(_ playerId: PlayerId) -> SupportedPlayer {
        switch playerId {
        case .spotify: return .spotify
        case .music: return .music
        }
    }
}
