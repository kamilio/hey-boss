import SwiftUI

struct ReadAloudView: View {
    @Bindable var player: ReadAloudPlayer
    @Environment(\.colorScheme) private var colorScheme
    let close: () -> Void
    @State private var replay: Task<Void, Never>?
    private var active: Bool { player.state == .speaking || player.state == .paused }
    private var status: String {
        switch player.state {
        case .loading: return "Preparing your text…"
        case .speaking: return "Reading aloud"
        case .paused: return "Paused"
        case .finished: return "Finished reading"
        case .stopped: return "Stopped"
        case .failed: return "Unable to read"
        }
    }
    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 20) {
                        HStack(spacing: 14) {
                            Image(systemName: "waveform").font(.title2).foregroundStyle(.tint)
                                .frame(width: 50, height: 50).background(.tint.opacity(0.1), in: RoundedRectangle(cornerRadius: 15))
                            VStack(alignment: .leading, spacing: 4) {
                                Text(status).font(.headline).accessibilityIdentifier("readerStatus")
                                Text("On-device voice · No chat message").font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer(minLength: 0)
                            if player.state == .loading { ProgressView().accessibilityLabel("Loading shared content") }
                        }
                        if let error = player.error {
                            Label(error, systemImage: "exclamationmark.circle").foregroundStyle(.secondary)
                                .accessibilityIdentifier("readerError")
                        }
                        if let document = player.document {
                            VStack(alignment: .leading, spacing: 8) {
                                Text(document.title).font(.title2.weight(.semibold)).textSelection(.enabled)
                                if let source = document.source, !source.isEmpty { Text(source).font(.subheadline).foregroundStyle(.secondary) }
                            }
                            Text(player.document?.text ?? "").font(.body).lineSpacing(6).textSelection(.enabled)
                                .accessibilityIdentifier("readerText")
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading).padding(24)
                }
                if player.document != nil {
                    VStack(spacing: 16) {
                        ProgressView(value: player.progress).accessibilityLabel("Reading progress")
                        HStack(spacing: 12) {
                            if active {
                                Button { player.togglePause() } label: {
                                    Label(player.state == .paused ? "Resume" : "Pause", systemImage: player.state == .paused ? "play.fill" : "pause.fill")
                                        .frame(maxWidth: .infinity, minHeight: 40)
                                        .foregroundStyle(colorScheme == .dark ? Color.black : Color.white)
                                }.buttonStyle(.borderedProminent).accessibilityIdentifier("readerPause")
                                Button { replay?.cancel(); player.stop() } label: {
                                    Label("Stop", systemImage: "stop.fill").frame(minHeight: 40)
                                }.buttonStyle(.bordered).accessibilityIdentifier("readerStop")
                            } else {
                                Button {
                                    guard let document = player.document else { return }
                                    replay?.cancel()
                                    replay = Task { try? await player.read(document) }
                                } label: {
                                    Label("Read again", systemImage: "play.fill").frame(maxWidth: .infinity, minHeight: 40)
                                        .foregroundStyle(colorScheme == .dark ? Color.black : Color.white)
                                }.buttonStyle(.borderedProminent).accessibilityIdentifier("readerReplay")
                            }
                        }.controlSize(.large)
                    }.padding(24).background(.regularMaterial)
                }
            }
            .background(Color(uiColor: .systemGroupedBackground))
            .navigationTitle("Read Aloud").navigationBarTitleDisplayMode(.inline)
            .toolbarColorScheme(colorScheme, for: .navigationBar)
            .toolbarBackground(.visible, for: .navigationBar)
            .toolbar { ToolbarItem(placement: .topBarTrailing) { Button("Done", action: close).fontWeight(.semibold) } }
        }
        .tint(Color(uiColor: UIColor { $0.userInterfaceStyle == .dark ? UIColor(red: 0.63, green: 0.69, blue: 1, alpha: 1) : UIColor(red: 0.275, green: 0.333, blue: 0.71, alpha: 1) }))
        .onDisappear { replay?.cancel(); player.stop() }
    }
}
