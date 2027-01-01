import Foundation

/// Application Support paths for the lyrics cache and the default local folder.
enum LyricsPaths {
    static var supportDirectory: URL {
        let root = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        let dir = root.appendingPathComponent("Lyrelight", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    static var cacheDatabase: URL {
        supportDirectory.appendingPathComponent("lyrics-cache.sqlite")
    }

    static var defaultLocalFolder: URL {
        let dir = supportDirectory.appendingPathComponent("Lyrics", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }
}

enum LyricsSettingsStore {
    static let orderKey = "lyrics.providerOrder"
    static let localFolderKey = "lyrics.localFolder"
    static let enabledPrefix = "lyrics.providerEnabled."

    static func loadOrder() -> [String] {
        UserDefaults.standard.stringArray(forKey: orderKey) ?? ["local-lrc", "lrclib"]
    }

    static func saveOrder(_ order: [String]) {
        UserDefaults.standard.set(order, forKey: orderKey)
    }

    static func isEnabled(_ id: String) -> Bool {
        if UserDefaults.standard.object(forKey: enabledPrefix + id) == nil {
            return true
        }
        return UserDefaults.standard.bool(forKey: enabledPrefix + id)
    }

    static func setEnabled(_ id: String, _ enabled: Bool) {
        UserDefaults.standard.set(enabled, forKey: enabledPrefix + id)
    }

    static func localFolder() -> URL {
        if let path = UserDefaults.standard.string(forKey: localFolderKey), !path.isEmpty {
            return URL(fileURLWithPath: path, isDirectory: true)
        }
        return LyricsPaths.defaultLocalFolder
    }

    static func setLocalFolder(_ url: URL) {
        UserDefaults.standard.set(url.path, forKey: localFolderKey)
    }
}
