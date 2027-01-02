import Foundation

/// Last observed System Audio Recording state. The first process-tap start
/// raises the TCC prompt. Denied System Audio keeps Glow off.
enum SystemAudioPermissionStore {
    private static let key = "app.lyrelight.systemAudioPermission"

    static func load() -> SystemAudioPermission {
        switch UserDefaults.standard.string(forKey: key) {
        case "allowed": return .allowed
        case "denied": return .denied
        case "notDetermined": return .notDetermined
        default: return .unknown
        }
    }

    static func save(_ permission: SystemAudioPermission) {
        let raw: String
        switch permission {
        case .allowed: raw = "allowed"
        case .denied: raw = "denied"
        case .notDetermined: raw = "notDetermined"
        case .unknown: raw = "unknown"
        }
        UserDefaults.standard.set(raw, forKey: key)
    }
}

enum SystemAudioPermissionProbe {
    /// Map a process-tap OSStatus onto the core permission enum.
    static func permission(fromTapStatus status: OSStatus, started: Bool) -> SystemAudioPermission {
        if started {
            return .allowed
        }
        // Common TCC denials surface as a failed tap create. Treat unknown
        // failures as not-determined so the next play can prompt again.
        if status != noErr {
            return .denied
        }
        return .unknown
    }
}
