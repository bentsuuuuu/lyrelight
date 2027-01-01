import AppKit
import SwiftUI

/// Click-through overlay that stays above fullscreen apps (FR-LD-01).
final class LyricsOverlayPanel: NSPanel {
    init() {
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: 960, height: 175),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        ignoresMouseEvents = true
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        isFloatingPanel = true
        // isFloatingPanel resets the level to .floating; set screenSaver after.
        level = .screenSaver
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        animationBehavior = .none
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

struct LyricsOverlayView: View {
    var frame: OverlayFrame

    var body: some View {
        VStack(spacing: 8) {
            if let agent = frame.agent, !agent.isEmpty {
                Text(agent)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.white.opacity(0.8))
            }
            if frame.hasLyrics {
                karaokeLine
                if let background = frame.backgroundText, !background.isEmpty {
                    Text(background)
                        .font(.title3)
                        .foregroundStyle(.white.opacity(0.55))
                }
                if frame.estimated {
                    Text("estimated")
                        .font(.caption2)
                        .foregroundStyle(.white.opacity(0.6))
                }
            }
        }
        .padding(.horizontal, 28)
        .padding(.vertical, 16)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.black.opacity(frame.hasLyrics ? 0.28 : 0))
    }

    @ViewBuilder
    private var karaokeLine: some View {
        let text = frame.words.isEmpty ? frame.lineText : frame.words.map(\.text).joined()
        Text(text)
            .font(.system(size: 34, weight: .semibold))
            .foregroundStyle(.white)
            .multilineTextAlignment(.center)
            .textRenderer(
                KaraokeFillRenderer(
                    words: frame.words,
                    wordIndex: frame.wordIndex.map(Int.init),
                    fill: frame.fill
                )
            )
    }
}

@MainActor
final class LyricsOverlayController {
    private let panel = LyricsOverlayPanel()
    private var hosting: NSHostingView<LyricsOverlayView>?

    func show() {
        positionOnMainScreen()
        panel.orderFrontRegardless()
    }

    func hide() {
        panel.orderOut(nil)
    }

    func update(_ frame: OverlayFrame) {
        let view = LyricsOverlayView(frame: frame)
        if let hosting {
            hosting.rootView = view
        } else {
            let hosting = NSHostingView(rootView: view)
            hosting.frame = panel.contentView?.bounds ?? .zero
            hosting.autoresizingMask = [.width, .height]
            panel.contentView = hosting
            self.hosting = hosting
        }
        if frame.hasLyrics {
            show()
        } else {
            hide()
        }
    }

    private func positionOnMainScreen() {
        guard let screen = NSScreen.main else { return }
        let visible = screen.visibleFrame
        let size = panel.frame.size
        let origin = NSPoint(
            x: visible.midX - size.width / 2,
            y: visible.minY + 48
        )
        panel.setFrame(NSRect(origin: origin, size: size), display: true)
    }
}
