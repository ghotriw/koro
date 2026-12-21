import SwiftUI

/// The player of the reader's chapter: time, progress and the transport buttons. Shared by the reader of one entry
/// and the continuous reader of a book.
struct PlayerBar: View {
    let viewModel: PlaybackViewModel
    let scheme: ColorScheme
    let hasSource: Bool
    let canPlay: Bool
    /// Whether Previous or Next apply: they drive the session, so they need it to hold this chapter.
    let canMove: (PlaybackDirection) -> Bool
    let move: (PlaybackDirection) -> Void
    /// Play or pause. The reader decides what else it means (the continuous reader starts following).
    let toggle: () -> Void

    @AppStorage("playerSkipSeconds") private var skipSeconds: Int = 10

    var body: some View {
        VStack(spacing: 0) {
            PlayerProgress(viewModel: viewModel, hasSource: hasSource)
                .id(viewModel.entryID)

            HStack(spacing: 0) {
                Button(action: { move(.backward) }) {
                    transportIcon("backward.end.fill", size: 14)
                }
                .disabled(!canMove(.backward))
                .accessibilityLabel("Previous")

                Button(action: { viewModel.skip(by: -Double(skipSeconds)) }) {
                    transportIcon("gobackward.\(skipSeconds)", size: 21)
                }
                .disabled(!hasSource)
                .accessibilityLabel("Skip back \(skipSeconds) seconds")
                #if os(macOS)
                    .keyboardShortcut(.leftArrow, modifiers: [])
                #endif

                Button(action: toggle) {
                    Image(systemName: viewModel.isPlaying ? "pause.fill" : "play.fill")
                        .font(.system(size: 29))
                        .frame(width: 64, height: 44)
                        .contentShape(Circle())
                }
                .disabled(!canPlay)
                .accessibilityLabel(viewModel.isPlaying ? "Pause" : "Play")
                #if os(macOS)
                    .keyboardShortcut(.space, modifiers: [])
                #endif

                Button(action: { viewModel.skip(by: Double(skipSeconds)) }) {
                    transportIcon("goforward.\(skipSeconds)", size: 21)
                }
                .disabled(!hasSource)
                .accessibilityLabel("Skip forward \(skipSeconds) seconds")
                #if os(macOS)
                    .keyboardShortcut(.rightArrow, modifiers: [])
                #endif

                Button(action: { move(.forward) }) {
                    transportIcon("forward.end.fill", size: 14)
                }
                .disabled(!canMove(.forward))
                .accessibilityLabel("Next")
            }
        }
        .buttonStyle(.plain)
        .frame(maxWidth: 420)
        .padding(.horizontal, 24)
        .padding(.bottom, 8)
        .frame(maxWidth: .infinity)
        .environment(\.colorScheme, scheme)
    }

    private func transportIcon(_ symbol: String, size: CGFloat) -> some View {
        Image(systemName: symbol)
            .font(.system(size: size, weight: .medium))
            .frame(minWidth: 44, maxWidth: 56, minHeight: 44)
            .contentShape(Rectangle())
    }

}

private struct PlayerProgress: View {
    let viewModel: PlaybackViewModel
    let hasSource: Bool
    @AppStorage("playerShowsRemainingTime") private var showsRemainingTime = false
    @State private var dragging: Double?

    var body: some View {
        let speech = viewModel.speechProgress
        let duration = viewModel.duration ?? 0
        let elapsed = dragging.map { $0 * duration } ?? viewModel.currentTime
        let progress = speech ?? (duration > 0 ? min(max(elapsed / duration, 0), 1) : 0)
        let value = dragging ?? progress
        HStack(spacing: 10) {
            if hasSource && speech == nil {
                Text(formatTimer(elapsed))
            }
            Slider(
                value: Binding(get: { value }, set: { dragging = $0 }),
                onEditingChanged: { editing in
                    guard !editing, let dragging else { return }
                    self.dragging = nil
                    if speech != nil {
                        viewModel.seekSpeech(to: dragging)
                    } else if duration > 0 {
                        viewModel.seek(to: dragging * duration)
                    }
                }
            )
            .disabled(!hasSource || (speech == nil && duration <= 0))
            .accessibilityLabel("Chapter progress")
            if speech != nil {
                Text(value.formatted(.percent.precision(.fractionLength(0))))
            } else if hasSource {
                Button {
                    showsRemainingTime.toggle()
                } label: {
                    Text(timerText(elapsed: elapsed))
                        .frame(height: 32)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel(showsRemainingTime ? "Remaining time" : "Total time")
                .accessibilityValue(Text(timerText(elapsed: elapsed)))
            }
        }
        .font(.system(size: 12, weight: .medium).monospacedDigit())
        .foregroundStyle(.secondary)
        .frame(height: 32)
        .onChange(of: speech != nil) { dragging = nil }
        .onChange(of: hasSource) { dragging = nil }
    }

    private func timerText(elapsed: TimeInterval) -> String {
        guard let duration = viewModel.duration else { return "–:––" }
        guard showsRemainingTime else { return formatTimer(duration) }
        let remaining = max(0, duration - elapsed)
        return remaining > 0 ? "−" + formatTimer(remaining.rounded(.up)) : "0:00"
    }

    private func formatTimer(_ seconds: TimeInterval) -> String {
        guard seconds.isFinite, seconds >= 0 else { return "0:00" }
        let total = Int(seconds)
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        if h > 0 {
            return String(format: "%d:%02d:%02d", h, m, s)
        }
        return String(format: "%d:%02d", m, s)
    }
}

extension View {
    /// Asks before Next or Previous leaves a book chapter that is already listened to. The move opens the other
    /// chapter at its beginning; declining changes nothing.
    /// - Parameters:
    ///   - shown: the chapter the screen shows; a question about another one is stale and withdrawn.
    ///   - onMoved: called after the user confirmed and the session moved.
    func confirmsChapterMove(in session: PlaybackSession, shown: UUID, onMoved: @escaping () -> Void) -> some View {
        let direction = session.pendingMove?.direction
        let title = direction == .backward ? "Go to the previous chapter?" : "Go to the next chapter?"
        let action = direction == .backward ? "Go to the previous chapter" : "Go to the next chapter"
        return confirmationDialog(
            title,
            isPresented: Binding(
                get: { session.pendingMove != nil },
                set: { if !$0 { session.cancelPendingMove() } }),
            titleVisibility: .visible
        ) {
            Button(action) {
                if session.confirmPendingMove() { onMoved() }
            }
            Button("Stay Here", role: .cancel) {}
        } message: {
            Text("It starts from the beginning. You have already gone through part of this chapter.")
        }
        .onChange(of: shown) { session.cancelPendingMove() }
        .onDisappear { session.cancelPendingMove() }
    }
}
