import AppKit
import Darwin
import Foundation

// Based on the SkyLight space-delegation approach from Lakr233/SkyLightWindow (MIT).
enum SkyLightSpaceLevel: Int32 {
    case defaultLevel = 0
    case setupAssistant = 100
    case securityAgent = 200
    case screenLock = 300
    case notificationCenterAtScreenLock = 400
    case bootProgress = 500
    case voiceOver = 600
}

struct SkyLightInitReport {
    let frameworkPath: String
    let connection: Int32
    let space: Int32
    let requestedLevel: Int32
    let setLevelResult: Int32
    let showSpacesResult: Int32
}

final class SkyLightOperator {
    typealias F_SLSMainConnectionID = @convention(c) () -> Int32
    typealias F_SLSSpaceCreate = @convention(c) (Int32, Int32, Int32) -> Int32
    typealias F_SLSSpaceSetAbsoluteLevel = @convention(c) (Int32, Int32, Int32) -> Int32
    typealias F_SLSShowSpaces = @convention(c) (Int32, CFArray) -> Int32
    typealias F_SLSSpaceAddWindowsAndRemoveFromSpaces = @convention(c) (Int32, Int32, CFArray, Int32) -> Int32

    private let slsMainConnectionID: F_SLSMainConnectionID
    private let slsSpaceCreate: F_SLSSpaceCreate
    private let slsSpaceSetAbsoluteLevel: F_SLSSpaceSetAbsoluteLevel
    private let slsShowSpaces: F_SLSShowSpaces
    private let slsSpaceAddWindowsAndRemoveFromSpaces: F_SLSSpaceAddWindowsAndRemoveFromSpaces

    let connection: Int32
    let space: Int32
    let report: SkyLightInitReport

    init(level: Int32 = SkyLightSpaceLevel.notificationCenterAtScreenLock.rawValue) throws {
        let candidatePaths = [
            "/System/Library/PrivateFrameworks/SkyLight.framework/Versions/A/SkyLight",
            "/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight",
        ]

        var loadedHandle: UnsafeMutableRawPointer?
        var chosenPath = ""
        for path in candidatePaths {
            if let handle = dlopen(path, RTLD_NOW) {
                loadedHandle = handle
                chosenPath = path
                break
            }
        }

        guard let handle = loadedHandle else {
            let reason = dlerror().map { String(cString: $0) } ?? "unknown dlopen error"
            throw NSError(
                domain: "SkyLightOperator",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "Failed to dlopen SkyLight: \(reason)"]
            )
        }

        func loadSymbol<T>(_ name: String, as type: T.Type) throws -> T {
            guard let ptr = dlsym(handle, name) else {
                let reason = dlerror().map { String(cString: $0) } ?? "symbol not found"
                throw NSError(
                    domain: "SkyLightOperator",
                    code: 2,
                    userInfo: [NSLocalizedDescriptionKey: "Missing symbol \(name): \(reason)"]
                )
            }
            return unsafeBitCast(ptr, to: type)
        }

        slsMainConnectionID = try loadSymbol("SLSMainConnectionID", as: F_SLSMainConnectionID.self)
        slsSpaceCreate = try loadSymbol("SLSSpaceCreate", as: F_SLSSpaceCreate.self)
        slsSpaceSetAbsoluteLevel = try loadSymbol("SLSSpaceSetAbsoluteLevel", as: F_SLSSpaceSetAbsoluteLevel.self)
        slsShowSpaces = try loadSymbol("SLSShowSpaces", as: F_SLSShowSpaces.self)
        slsSpaceAddWindowsAndRemoveFromSpaces = try loadSymbol(
            "SLSSpaceAddWindowsAndRemoveFromSpaces",
            as: F_SLSSpaceAddWindowsAndRemoveFromSpaces.self
        )

        connection = slsMainConnectionID()
        space = slsSpaceCreate(connection, 1, 0)
        let setLevelResult = slsSpaceSetAbsoluteLevel(connection, space, level)
        let showSpacesResult = slsShowSpaces(connection, [space] as CFArray)

        report = SkyLightInitReport(
            frameworkPath: chosenPath,
            connection: connection,
            space: space,
            requestedLevel: level,
            setLevelResult: setLevelResult,
            showSpacesResult: showSpacesResult
        )
    }

    @discardableResult
    func delegateWindow(_ window: NSWindow) -> Int32 {
        slsSpaceAddWindowsAndRemoveFromSpaces(
            connection,
            space,
            [window.windowNumber] as CFArray,
            7
        )
    }
}

final class TopmostWindow: NSWindow {
    init(screen: NSScreen, clickThrough: Bool) {
        super.init(
            contentRect: screen.frame,
            styleMask: [.borderless, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )

        isOpaque = false
        alphaValue = 1
        titleVisibility = .hidden
        titlebarAppearsTransparent = true
        backgroundColor = .clear
        isMovable = false
        ignoresMouseEvents = clickThrough
        collectionBehavior = [
            .fullScreenAuxiliary,
            .stationary,
            .canJoinAllSpaces,
            .ignoresCycle,
        ]
        hasShadow = false
        canBecomeVisibleWithoutLogin = true
        level = NSWindow.Level(rawValue: Int(Int32.max - 2))
    }

    override var canBecomeKey: Bool { !ignoresMouseEvents }
    override var canBecomeMain: Bool { !ignoresMouseEvents }
}
