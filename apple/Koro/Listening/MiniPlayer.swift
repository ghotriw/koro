import KoroBindings
import SwiftUI

/// What plays, on screens that do not show it. A tap opens its text.
struct MiniPlayer: View {
    /// The entry whose player the screen shows.
    let shown: String?
    let open: (Opening) -> Void
    @Environment(LibraryModel.self) private var library
    @Environment(PlayerModel.self) private var player
    @Environment(WindowModel.self) private var window

    var body: some View {
        let held = player.held
        if let entry = held.entry, !held.isPreview, entry != shown {
            let folder = library.folder(held.folder)
            VStack(spacing: 8) {
                HStack(spacing: 12) {
                    Button { Task { await show(entry) } } label: {
                        HStack(spacing: 12) {
                            Cover(title: held.title, path: folder?.cover, symbol: folder?.symbol ?? "doc.text", size: 44)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(held.title).font(.subheadline.weight(.medium)).lineLimit(1)
                                if let folder { Text(folder.name).font(.caption).foregroundStyle(.secondary).lineLimit(1) }
                                if held.state == .finished { Text("Finished").font(.caption).foregroundStyle(.secondary) }
                                if held.preparesSpeech {
                                    Text("Preparing speech…").font(.caption).foregroundStyle(.secondary)
                                }
                                PlayerMessages(held: held)
                            }
                            Spacer(minLength: 0)
                        }
                        .contentShape(.rect)
                    }
                    .accessibilityLabel("Open \(held.title)")
                    if hasPlay { play }
                    button("Close", "xmark.circle.fill") { player.press(.close, from: .miniPlayer) }
                }
                MissingModel(held: held)
                WaitingRecording(held: held)
            }
            .buttonStyle(.plain)
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .glassEffect(in: .rect(cornerRadius: 20))
            .padding(.horizontal)
            .padding(.bottom, 8)
        }
    }

    private var hasPlay: Bool {
        switch player.held.state {
        case .failed, .finished, .idle: false
        case .preparing, .playing, .paused, .waiting: true
        }
    }

    @ViewBuilder private var play: some View {
        if player.held.state == .preparing {
            ProgressView().controlSize(.small).frame(width: 44, height: 44)
        } else if player.held.isWanted {
            button("Pause", "pause.fill") { player.press(.pause, from: .miniPlayer) }
        } else {
            button("Play", "play.fill") { player.press(.play, from: .miniPlayer) }
        }
    }

    private func button(_ name: LocalizedStringKey, _ symbol: String, _ act: @escaping () -> Void) -> some View {
        Button(action: act) { Image(systemName: symbol).font(.title2).frame(width: 44, height: 44).contentShape(.rect) }
            .accessibilityLabel(name)
    }

    private func show(_ id: String) async {
        await library.attempt(in: window) {
            if let entry = try await library.find({ try $0.entry(id: id) }) { open(.entry(entry)) }
        }
    }
}
