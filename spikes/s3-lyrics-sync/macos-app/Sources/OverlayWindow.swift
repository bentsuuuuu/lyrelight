import AppKit
import SwiftUI

/// Borderless, transparent, click-through overlay panel that floats above desktop & fullscreen spaces.
final class LyricsOverlayPanel: NSPanel {
    init(screen: NSScreen, clickThrough: Bool, hideFromScreenCapture: Bool) {
        super.init(
            contentRect: screen.frame,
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
        ZStack(alignment: .bottom) {
            Color.clear

            if model.targetFps > 0 {
                if model.isPlaying {
                    TimelineView(.periodic(from: .now, by: 1.0 / Double(model.targetFps))) { _ in
                        overlayCard(nowNs: DispatchTime.now().uptimeNanoseconds)
                    }
                } else {
                    overlayCard(nowNs: DispatchTime.now().uptimeNanoseconds)
                }
            } else {
                TimelineView(.animation(paused: !model.isPlaying)) { _ in
                    overlayCard(nowNs: DispatchTime.now().uptimeNanoseconds)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder
    private func overlayCard(nowNs: UInt64) -> some View {
        let snap = model.syncEngine.queryAt(nowMonotonicNs: nowNs)
        let _ = model.onTimelineTick?(nowNs, snap)

        VStack(spacing: 10) {
            // Compact telemetry header
            HStack(spacing: 10) {
                Circle()
                    .fill(snap.isPlaying ? Color.green : Color.orange)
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
                Text(String(format: "%.2fs", snap.positionMs / 1000.0))
                    .font(.system(size: 11, weight: .bold, design: .monospaced))
                    .foregroundStyle(Color.yellow)
            }

            // Active lyric line with SwiftUI TextRenderer word-by-word karaoke fill
            let activeText = snap.currentLineText.isEmpty ? "♪  ♪  ♪" : snap.currentLineText
            let activeWordIdx = snap.activeWordIndex.map { Int($0) } ?? -1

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

            // Upcoming line preview
            Text(snap.nextLineText.isEmpty ? " " : snap.nextLineText)
                .font(.system(size: 18, weight: .medium, design: .rounded))
                .foregroundStyle(Color.white.opacity(0.55))
                .lineLimit(1)

            if !model.statusLine.isEmpty {
                Text(model.statusLine)
                    .font(.system(size: 11, weight: .regular, design: .monospaced))
                    .foregroundStyle(Color.white.opacity(0.65))
            }
        }
        .padding(.horizontal, 28)
        .padding(.vertical, 18)
        .frame(maxWidth: 960)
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
        .padding(.bottom, 64)
    }
}
