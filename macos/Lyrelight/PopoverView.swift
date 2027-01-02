import AppKit
import SwiftUI

/// Menu-bar popover: current track, artwork, transport, and the VS-01 checklist.
struct PopoverView: View {
    @ObservedObject var controller: NowPlayingController
    @ObservedObject var lyrics: LyricsController

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            nowPlaying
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

    private var checklist: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Status")
                .font(.subheadline.weight(.semibold))
            checklistRow(controller.evaluation.checklist.player)
            checklistRow(controller.evaluation.checklist.automation)
            checklistRow(controller.evaluation.checklist.currentTrack)
            lyricsChecklistRow(lyrics.checklist)
            Button("Open System Settings") {
                SystemSettingsOpener.openAutomation()
            }
            Divider()
            providerSettings
        }
    }

    private var providerSettings: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Lyrics providers")
                .font(.subheadline.weight(.semibold))
            ForEach(Array(lyrics.providers.enumerated()), id: \.element.id) { index, provider in
                HStack {
                    Toggle(provider.displayName, isOn: Binding(
                        get: { provider.enabled },
                        set: { lyrics.setProviderEnabled(provider.id, enabled: $0) }
                    ))
                    .toggleStyle(.checkbox)
                    Spacer()
                    Button("Up") { lyrics.moveProvider(provider.id, offset: -1) }
                        .disabled(index == 0)
                    Button("Down") { lyrics.moveProvider(provider.id, offset: 1) }
                        .disabled(index == lyrics.providers.count - 1)
                }
                .font(.caption)
            }
            Text("Local folder: \(lyrics.localFolderPath)")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(2)
            Button("Choose local lyrics folder…") {
                lyrics.chooseLocalFolder()
            }
            .font(.caption)
        }
    }

    private func lyricsChecklistRow(_ row: LyricsChecklistRow) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Circle()
                .fill(lyricsColor(for: row.tone))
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

    private func lyricsColor(for tone: LyricsChecklistTone) -> Color {
        switch tone {
        case .green: return .green
        case .amber: return .orange
        case .red: return .red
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
