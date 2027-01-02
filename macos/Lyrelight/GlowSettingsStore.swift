import Foundation

/// Persists live Glow controls. Changes apply without restart (FR-GL-04).
enum GlowSettingsStore {
    private static let prefix = "app.lyrelight.glow."

    static func load() -> GlowSettings {
        var settings = defaultGlowSettings()
        let defaults = UserDefaults.standard
        if defaults.object(forKey: prefix + "enabled") != nil {
            settings.enabled = defaults.bool(forKey: prefix + "enabled")
        }
        if let raw = defaults.string(forKey: prefix + "style"),
           let style = style(from: raw) {
            settings.style = style
        }
        if let raw = defaults.string(forKey: prefix + "colorMode") {
            settings.colorMode = raw == "single" ? .single : .twoColorGradient
        }
        if let raw = defaults.string(forKey: prefix + "drive") {
            settings.drive = raw == "steady" ? .steady : .beat
        }
        if defaults.object(forKey: prefix + "thickness") != nil {
            settings.thickness = defaults.float(forKey: prefix + "thickness")
        }
        if defaults.object(forKey: prefix + "glow") != nil {
            settings.glow = defaults.float(forKey: prefix + "glow")
        }
        if defaults.object(forKey: prefix + "attackMs") != nil {
            settings.attackMs = defaults.float(forKey: prefix + "attackMs")
        }
        if defaults.object(forKey: prefix + "releaseMs") != nil {
            settings.releaseMs = defaults.float(forKey: prefix + "releaseMs")
        }
        if let raw = defaults.string(forKey: prefix + "displayTarget"),
           let target = displayTarget(from: raw) {
            settings.displayTarget = target
        }
        return clampGlowSettings(settings: settings)
    }

    static func save(_ settings: GlowSettings) {
        let defaults = UserDefaults.standard
        defaults.set(settings.enabled, forKey: prefix + "enabled")
        defaults.set(styleName(settings.style), forKey: prefix + "style")
        defaults.set(settings.colorMode == .single ? "single" : "two", forKey: prefix + "colorMode")
        defaults.set(settings.drive == .steady ? "steady" : "beat", forKey: prefix + "drive")
        defaults.set(settings.thickness, forKey: prefix + "thickness")
        defaults.set(settings.glow, forKey: prefix + "glow")
        defaults.set(settings.attackMs, forKey: prefix + "attackMs")
        defaults.set(settings.releaseMs, forKey: prefix + "releaseMs")
        defaults.set(displayTargetName(settings.displayTarget), forKey: prefix + "displayTarget")
    }

    static func styleName(_ style: GlowStyle) -> String {
        switch style {
        case .g1Pulse: return "g1"
        case .g3FlowTrace: return "g3"
        case .g7Breathing: return "g7"
        case .g8Aurora: return "g8"
        }
    }

    static func displayName(_ style: GlowStyle) -> String {
        switch style {
        case .g1Pulse: return "G1 Pulse"
        case .g3FlowTrace: return "G3 Flow trace"
        case .g7Breathing: return "G7 Breathing"
        case .g8Aurora: return "G8 Aurora"
        }
    }

    private static func style(from raw: String) -> GlowStyle? {
        switch raw {
        case "g1": return .g1Pulse
        case "g3": return .g3FlowTrace
        case "g7": return .g7Breathing
        case "g8": return .g8Aurora
        default: return nil
        }
    }

    private static func displayTargetName(_ target: DisplayTarget) -> String {
        switch target {
        case .builtIn: return "builtIn"
        case .external: return "external"
        case .all: return "all"
        }
    }

    private static func displayTarget(from raw: String) -> DisplayTarget? {
        switch raw {
        case "builtIn": return .builtIn
        case "external": return .external
        case "all": return .all
        default: return nil
        }
    }
}
