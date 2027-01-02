import AppKit
import CoreGraphics

struct DisplayInfo: Equatable {
    var id: CGDirectDisplayID
    var isBuiltin: Bool
    var frame: CGRect
}

@MainActor
enum DisplayCatalog {
    static func attached() -> [DisplayInfo] {
        NSScreen.screens.compactMap { screen in
            guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else {
                return nil
            }
            let displayID = CGDirectDisplayID(number.uint32Value)
            return DisplayInfo(
                id: displayID,
                isBuiltin: CGDisplayIsBuiltin(displayID) != 0,
                frame: screen.frame
            )
        }
    }

    static func screens(matching target: DisplayTarget) -> [NSScreen] {
        NSScreen.screens.filter { screen in
            guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else {
                return target == .all
            }
            let builtin = CGDisplayIsBuiltin(CGDirectDisplayID(number.uint32Value)) != 0
            return displayMatchesTarget(target: target, isBuiltin: builtin)
        }
    }
}
