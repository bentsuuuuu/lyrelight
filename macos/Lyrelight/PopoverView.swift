import AppKit
import SwiftUI

/// Menu-bar popover: current track, artwork, transport, Glow controls, and checklist.
struct PopoverView: View {
    @ObservedObject var controller: NowPlayingController
    @ObservedObject var glow: GlowController

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            nowPlaying
            Divider()
            glowControls
            Divider()
            checklist
            Divider()
            HStack {
                Spacer()
                Button("Quit \(productName())") {
                    NSApplication.shared.terminate(nil)
                }
                .keyboardShortcut("q")
            }
        }
        .padding(14)
        .frame(width: 340)
        .onAppear {
            glow.popoverAppeared()
        }
    }

    @ViewBuilder
    private var nowPlaying: some View {
        if let track = controller.evaluation.selected {
            HStack(alignment: .top, spacing: 12) {
                artwork
                VStack(alignment: .leading, spacing: 4) {
                    Text(track.title)
                        .font(.headline)
                        .lineLimit(2)
                    Text(track.artist)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    if let album = track.album, !album.isEmpty {
                        Text(album)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Text(track.player == .spotify ? "Spotify" : "Music.app")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
            }
            transport(track)
        } else {
            Text("No track playing")
                .font(.headline)
            Text(controller.evaluation.checklist.currentTrack.detail)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        if !controller.evaluation.lyricsModuleAllowed {
            Text("Lyrics stay off until Automation is granted. Glow can still run.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private var artwork: some View {
        Group {
            if let image = controller.artwork {
                Image(nsImage: image)
                    .resizable()
                    .scaledToFill()
            } else {
                RoundedRectangle(cornerRadius: 6)
                    .fill(.quaternary)
                    .overlay {
                        Image(systemName: "music.note")
                            .foregroundStyle(.secondary)
                    }
            }
        }
        .frame(width: 64, height: 64)
        .clipShape(RoundedRectangle(cornerRadius: 6))
    }

    private func transport(_ track: TrackSnapshot) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Button(track.playing ? "Pause" : "Play") {
                    controller.togglePlayPause()
                }
                Spacer()
                Text("\(PlaybackTimeFormat.mmss(controller.displayedPositionMs)) / \(durationLabel(track))")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            if let duration = track.durationMs, duration > 0 {
                Slider(
                    value: Binding(
                        get: { min(controller.displayedPositionMs, Double(duration)) },
                        set: { controller.seek(toPositionMs: $0) }
                    ),
                    in: 0...Double(duration)
                )
            } else {
                ProgressView(value: 0)
            }
            Text(track.playing ? "Playing" : "Paused")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private var glowControls: some View {
        VStack(alignment: .leading, spacing: 8) {
            Toggle("Glow", isOn: binding(\.enabled))
            Picker("Style", selection: binding(\.style)) {
                Text(GlowSettingsStore.displayName(.g1Pulse)).tag(GlowStyle.g1Pulse)
                Text(GlowSettingsStore.displayName(.g3FlowTrace)).tag(GlowStyle.g3FlowTrace)
                Text(GlowSettingsStore.displayName(.g7Breathing)).tag(GlowStyle.g7Breathing)
                Text(GlowSettingsStore.displayName(.g8Aurora)).tag(GlowStyle.g8Aurora)
            }
            Picker("Colour", selection: binding(\.colorMode)) {
                Text("Single").tag(ColorMode.single)
                Text("Two-colour").tag(ColorMode.twoColorGradient)
            }
            Picker("Drive", selection: binding(\.drive)) {
                Text("Beat").tag(DriveMode.beat)
                Text("Steady").tag(DriveMode.steady)
            }
            Picker("Displays", selection: binding(\.displayTarget)) {
                Text("Built-in").tag(DisplayTarget.builtIn)
                Text("External").tag(DisplayTarget.external)
                Text("All").tag(DisplayTarget.all)
            }
            labeledSlider("Thickness", value: binding(\.thickness), range: 0.25...3.0)
            labeledSlider("Glow", value: binding(\.glow), range: 0.15...2.5)
            labeledSlider("Attack", value: binding(\.attackMs), range: 1...80)
            labeledSlider("Release", value: binding(\.releaseMs), range: 20...800)
            if glow.settings.reduceMotion {
                Text("Reduce Motion is on. Glow uses static G1.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func labeledSlider(
        _ title: String,
        value: Binding<Float>,
        range: ClosedRange<Float>
    ) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(.caption)
                .foregroundStyle(.secondary)
            Slider(
                value: Binding(
                    get: { Double(value.wrappedValue) },
                    set: { value.wrappedValue = Float($0) }
                ),
                in: Double(range.lowerBound)...Double(range.upperBound)
            )
        }
    }

    private func binding<Value>(_ keyPath: WritableKeyPath<GlowSettings, Value>) -> Binding<Value> {
        Binding(
            get: { glow.settings[keyPath: keyPath] },
            set: { newValue in
                glow.updateSettings { $0[keyPath: keyPath] = newValue }
            }
        )
    }

    private var checklist: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Status")
                .font(.subheadline.weight(.semibold))
            checklistRow(controller.evaluation.checklist.player)
            checklistRow(controller.evaluation.checklist.automation)
            checklistRow(controller.evaluation.checklist.currentTrack)
            checklistRow(glow.systemAudioRow())
            HStack {
                Button("Automation Settings") {
                    SystemSettingsOpener.openAutomation()
                }
                Button("System Audio Settings") {
                    SystemSettingsOpener.openSystemAudio()
                }
            }
        }
    }

    private func checklistRow(_ row: ChecklistRow) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Circle()
                .fill(color(for: row.tone))
                .frame(width: 8, height: 8)
                .padding(.top, 4)
            VStack(alignment: .leading, spacing: 2) {
                Text(row.title)
                    .font(.caption.weight(.semibold))
                Text(row.detail)
                    .font(.caption)
                    .foregroundStyle(row.tone == .red ? Color.red : Color.secondary)
            }
            Spacer(minLength: 0)
        }
    }

    private func color(for tone: ChecklistTone) -> Color {
        switch tone {
        case .green: return .green
        case .amber: return .orange
        case .red: return .red
        }
    }

    private func durationLabel(_ track: TrackSnapshot) -> String {
        guard let duration = track.durationMs else { return "--:--" }
        return PlaybackTimeFormat.mmss(Double(duration))
    }
}
