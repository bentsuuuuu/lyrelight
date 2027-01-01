import AppKit
import SwiftUI

@main
struct LyrelightApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        MenuBarExtra(productName(), systemImage: "music.note") {
            PopoverView(controller: appDelegate.controller, lyrics: appDelegate.lyrics)
        }
        .menuBarExtraStyle(.window)
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let controller = NowPlayingController(source: ScriptingBridgePlayerSource())
    let lyrics: LyricsController

    override init() {
        let folder = LyricsSettingsStore.localFolder()
        let engine = LyricsEngine(
            cachePath: LyricsPaths.cacheDatabase.path,
            localFolder: folder.path
        )
        lyrics = LyricsController(engine: engine)
        super.init()
        lyrics.attach(nowPlaying: controller)
        controller.lyrics = lyrics
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        controller.start()
        lyrics.start()
    }
}
