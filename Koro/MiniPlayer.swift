import SwiftUI

/// The session's controls on screens that do not show the session's entry: the library, a folder and the reader
/// of another entry. Tapping it opens the entry that plays.
struct MiniPlayer: View {
    @Environment(PlaybackSession.self) private var session
    /// The entry the screen shows, if it shows one.
    var shownEntryID: UUID?
    let open: (Entry) -> Void

    var body: some View {
        if session.hasMiniPlayer, session.entryID != shownEntryID, let entry = session.currentEntry {
            HStack(spacing: 12) {
                Button {
                    open(entry)
                } label: {
                    HStack(spacing: 12) {
                        CoverArtwork(
                            title: entry.title, imageName: entry.folder?.coverImageName, size: 44, isFolder: false,
                            iconName: nil
                        )
                        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))

                        VStack(alignment: .leading, spacing: 2) {
                            Text(entry.title)
                                .font(.subheadline.weight(.medium))
                                .lineLimit(1)
                            if let folder = entry.folder?.name {
                                Text(folder)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            if let message = session.failureMessage {
                                Text(message)
                                    .font(.caption)
                                    .foregroundStyle(.red)
                                    .lineLimit(1)
                            } else if session.preparingSpeech {
                                Text("Preparing speech…")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            } else if session.state == .waiting {
                                Text(session.waitingStatus?.text ?? "No audio for this chapter yet")
                                    .font(.caption)
                                    .foregroundStyle(.orange)
                                    .lineLimit(2)
                            } else if session.state == .finished {
                                Text("Finished")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            if let title = session.skippedTitle {
                                Text("Skipped “\(title)”: the audio can't be played")
                                    .font(.caption)
                                    .foregroundStyle(.orange)
                                    .lineLimit(1)
                            }
                        }
                        Spacer(minLength: 0)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Open \(entry.title)")

                control
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .glassEffect(in: RoundedRectangle(cornerRadius: 20, style: .continuous))
            .padding(.horizontal, 16)
            .padding(.bottom, 8)
        }
    }

    @ViewBuilder private var control: some View {
        switch session.state {
        case .failed, .finished:
            closeButton
        case .idle:
            EmptyView()
        case .preparing, .ready:
            playPauseButton
        case .waiting:
            // Nothing will play until audio arrives, and the user may not want to wait: it can be closed.
            HStack(spacing: 0) {
                playPauseButton
                closeButton
            }
        }
    }

    private var closeButton: some View {
        Button {
            session.dismiss()
        } label: {
            Image(systemName: "xmark.circle.fill")
                .font(.title2)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Close")
    }

    private var playPauseButton: some View {
        Button {
            session.togglePlayback()
        } label: {
            if session.state == .preparing && session.playWhenReady {
                ProgressView()
                    .frame(width: 44, height: 44)
            } else {
                Image(systemName: session.playWhenReady ? "pause.fill" : "play.fill")
                    .font(.title2)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel(session.playWhenReady ? "Pause" : "Play")
    }
}

extension PlaybackSession {
    var failureMessage: String? {
        guard case .failed(let failure) = state else { return nil }
        switch failure {
        case .missing: return "The audio file is missing"
        case .removed: return "The audio was removed"
        case .unplayable: return "The audio can't be played"
        }
    }
}
