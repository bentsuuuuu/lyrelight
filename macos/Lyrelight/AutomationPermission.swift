import ApplicationServices
import Foundation

/// TCC Automation checks. `AEDeterminePermissionToAutomateTarget` hung on the
/// M2 Mac mini even with `askUserIfNeeded: false`, so it must never run on the
/// main thread.
enum AutomationPermissionProbe {
    static let queue = DispatchQueue(label: "app.lyrelight.automation")
    static let checkTimeout: TimeInterval = 2
    static let promptTimeout: TimeInterval = 120

    /// Maps an OSStatus from the Automation check onto the core permission enum.
    static func permission(from status: OSStatus) -> AutomationPermission {
        switch status {
        case noErr:
            return .allowed
        case OSStatus(-1743): // errAEEventNotPermitted
            return .denied
        case OSStatus(-1744): // errAEEventWouldRequireUserConsent
            return .notDetermined
        default:
            return .unknown
        }
    }

    /// Production entry: always hops off the caller, including the main thread.
    static func check(
        bundleIdentifier: String,
        askUserIfNeeded: Bool,
        timeout: TimeInterval
    ) -> OSStatus? {
        check(
            bundleIdentifier: bundleIdentifier,
            askUserIfNeeded: askUserIfNeeded,
            timeout: timeout,
            determine: determineOnCurrentThread
        )
    }

    /// Testable check. `determine` is invoked only off the main thread.
    static func check(
        bundleIdentifier: String,
        askUserIfNeeded: Bool,
        timeout: TimeInterval,
        determine: @escaping @Sendable (String, Bool) -> OSStatus
    ) -> OSStatus? {
        let box = StatusBox()
        let done = DispatchSemaphore(value: 0)
        queue.async {
            precondition(
                !Thread.isMainThread,
                "AEDeterminePermissionToAutomateTarget must never run on the main thread"
            )
            box.value = determine(bundleIdentifier, askUserIfNeeded)
            done.signal()
        }
        guard done.wait(timeout: .now() + timeout) == .success else {
            return nil
        }
        return box.value
    }

    /// Raw TCC call. Callers must already be off the main thread.
    static func determineOnCurrentThread(
        bundleIdentifier: String,
        askUserIfNeeded: Bool
    ) -> OSStatus {
        precondition(
            !Thread.isMainThread,
            "AEDeterminePermissionToAutomateTarget must never run on the main thread"
        )
        guard let target = NSAppleEventDescriptor(bundleIdentifier: bundleIdentifier).aeDesc else {
            return OSStatus(paramErr)
        }
        return AEDeterminePermissionToAutomateTarget(
            target,
            typeWildCard,
            typeWildCard,
            askUserIfNeeded
        )
    }

    private final class StatusBox: @unchecked Sendable {
        var value: OSStatus = OSStatus(paramErr)
    }
}
