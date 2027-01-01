import AppKit
import SwiftUI

@main
struct LyrelightApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        MenuBarExtra(productName(), systemImage: "music.note") {
            PopoverView(controller: appDelegate.controller, glow: appDelegate.glow)
        }
        .menuBarExtraStyle(.window)
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let controller = NowPlayingController(source: ScriptingBridgePlayerSource())
    lazy var glow = GlowController(nowPlaying: controller)

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        controller.start()
        glow.start()
    }
}
