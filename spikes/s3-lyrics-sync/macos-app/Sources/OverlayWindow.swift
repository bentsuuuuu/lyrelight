import AppKit
import SwiftUI

/// Borderless, transparent, click-through overlay panel sized tightly to the lyric capsule
/// so CoreAnimation/Metal only composites the lyric region instead of a full-screen surface.
final class LyricsOverlayPanel: NSPanel {
    static func capsuleFrame(for screen: NSScreen) -> NSRect {
        let visible = screen.visibleFrame
        let width = min(960.0, max(320.0, visible.width - 80.0))
        let height: CGFloat = 175.0
        let x = (visible.midX - width / 2.0).rounded()
        let y = (visible.minY + 56.0).rounded()
        return NSRect(x: x, y: y, width: width.rounded(), height: height)
    }

    init(screen: NSScreen, clickThrough: Bool, hideFromScreenCapture: Bool) {
        let frame = Self.capsuleFrame(for: screen)
        super.init(
            contentRect: frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )

        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        ignoresMouseEvents = clickThrough
        level = .floating
        collectionBehavior = [
            .canJoinAllSpaces,
            .fullScreenAuxiliary,
            .stationary,
            .ignoresCycle,
        ]
        sharingType = hideFromScreenCapture ? .none : .readOnly
        isReleasedWhenClosed = false
        hidesOnDeactivate = false
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

final class OverlayViewModel: ObservableObject {
    @Published var trackLabel: String = "Waiting for playback..."
    @Published var providerBadge: String = "idle"
    @Published var timingBadge: String = "—"
    @Published var fetchLatencyText: String = "—"
    @Published var statusLine: String = ""
    @Published var isPlaying: Bool = false

    let syncEngine: SyncEngine
    let renderMetrics: RenderMetricsCollector
    let textCache = KaraokeTextCache()
    let targetFps: Int
    let enableGlow: Bool
    var onTimelineTick: ((UInt64, SyncSnapshot) -> Void)?

    init(
        syncEngine: SyncEngine,
        renderMetrics: RenderMetricsCollector,
        targetFps: Int = 0,
        enableGlow: Bool = true
    ) {
        self.syncEngine = syncEngine
        self.renderMetrics = renderMetrics
        self.targetFps = targetFps
        self.enableGlow = enableGlow
    }
}

struct LyricsOverlayView: View {
    @ObservedObject var model: OverlayViewModel

    var body: some View {
        VStack(spacing: 10) {
            // Static telemetry header (outside TimelineView so CA caches it across frames)
            HStack(spacing: 10) {
                Circle()
                    .fill(model.isPlaying ? Color.green : Color.orange)
                    .frame(width: 9, height: 9)
                Text("LYRELIGHT S3")
                    .font(.system(size: 11, weight: .bold, design: .monospaced))
                    .foregroundStyle(Color.cyan)
                Text(model.trackLabel)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Color.white.opacity(0.9))
                    .lineLimit(1)
                Spacer()
                Text("\(model.providerBadge) · \(model.timingBadge) · \(model.fetchLatencyText)")
                    .font(.system(size: 11, weight: .medium, design: .monospaced))
                    .foregroundStyle(Color.white.opacity(0.75))
            }

            // TimelineView scoped strictly to the live lyric line + next-line preview
            if model.targetFps > 0 {
                if model.isPlaying {
                    TimelineView(.periodic(from: .now, by: 1.0 / Double(model.targetFps))) { _ in
                        lyricContent(nowNs: DispatchTime.now().uptimeNanoseconds)
                    }
                } else {
                    lyricContent(nowNs: DispatchTime.now().uptimeNanoseconds)
                }
            } else {
                TimelineView(.animation(paused: !model.isPlaying)) { _ in
                    lyricContent(nowNs: DispatchTime.now().uptimeNanoseconds)
                }
            }

            if !model.statusLine.isEmpty {
                Text(model.statusLine)
                    .font(.system(size: 11, weight: .regular, design: .monospaced))
                    .foregroundStyle(Color.white.opacity(0.65))
            }
        }
        .padding(.horizontal, 28)
        .padding(.vertical, 16)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(
            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .fill(Color.black.opacity(0.78))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .stroke(
                    LinearGradient(
                        colors: [Color.cyan.opacity(0.8), Color(red: 1.0, green: 0.25, blue: 0.65).opacity(0.8)],
                        startPoint: .leading,
                        endPoint: .trailing
                    ),
                    lineWidth: 2
                )
        )
        .padding(4)
    }

    @ViewBuilder
    private func lyricContent(nowNs: UInt64) -> some View {
        let snap = model.syncEngine.queryAt(nowMonotonicNs: nowNs)
        let _ = model.onTimelineTick?(nowNs, snap)
        let activeText = snap.currentLineText.isEmpty ? "♪  ♪  ♪" : snap.currentLineText
        let activeWordIdx = snap.activeWordIndex.map { Int($0) } ?? -1

        VStack(spacing: 8) {
            model.textCache.text(for: snap, fallbackText: activeText)
                .font(.system(size: 34, weight: .heavy, design: .rounded))
                .foregroundStyle(Color.white)
                .multilineTextAlignment(.center)
                .lineLimit(2)
                .textRenderer(
                    KaraokeFillTextRenderer(
                        activeWordIndex: activeWordIdx,
                        activeWordProgress: snap.wordProgress,
                        fillColor: Color(red: 0.25, green: 0.95, blue: 1.0),
                        unfilledColor: Color.white.opacity(0.40),
                        glowColor: Color(red: 0.25, green: 0.95, blue: 1.0),
                        enableGlow: model.enableGlow,
                        metrics: model.renderMetrics
                    )
                )
                .frame(maxWidth: .infinity, minHeight: 54, alignment: .center)

            Text(snap.nextLineText.isEmpty ? " " : snap.nextLineText)
                .font(.system(size: 18, weight: .medium, design: .rounded))
                .foregroundStyle(Color.white.opacity(0.55))
                .lineLimit(1)
        }
    }
}
