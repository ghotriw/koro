import KoroBindings
import SwiftUI

/// The player of a reader: the time, a slider and the buttons, for the chapter that the core says.
struct PlayerBar: View {
    let playback: ReaderPlayback
    /// The one it controls, as it is shown, to move in one without audio.
    let chapter: ReadingChapter?
    let press: (PlayerButton) -> Void
    @Environment(PlayerModel.self) private var player

    static let skip = 10.0

    private var controlsSound: Bool { playback.status?.controlsSound == true }
    private var isWanted: Bool { playback.status?.isWanted == true }
    private var hasAudio: Bool { playback.status?.hasAudio == true }

    var body: some View {
        VStack(spacing: 0) {
            if controlsSound {
                PlayerMessages(held: player.held)
                MissingModel(held: player.held)
                WaitingRecording(held: player.held)
            }
            // Another chapter must not get what the user drags in this one.
            let entry = playback.status?.entry
            HStack(spacing: 10) {
                PlayerProgress(playback: playback, hasAudio: hasAudio) { share in
                    guard let entry else { return }
                    if let duration = playback.progress.duration {
                        press(.seek(entry: entry, to: .seconds(share * duration)))
                    } else if let chapter, let text = chapter.text {
                        let offset = UInt32(share * Double(chapter.end - chapter.start))
                        press(.seek(entry: entry, to: .offset(offset: offset, text: text)))
                    }
                }
                .id(entry)
                RateMenu(rate: player.held.rate) { press(.setRate($0)) }.equatable()
            }
            .font(.system(size: 12, weight: .medium).monospacedDigit())
            .foregroundStyle(.secondary)
            .frame(height: 32)
            HStack(spacing: 0) {
                button("Previous", "backward.end.fill", 14) { press(.previous) }
                    .disabled(playback.status?.canGoPrevious != true)
                button("Skip back 10 seconds", "gobackward.10", 21) { press(.skip(-Self.skip)) }
                    .disabled(playback.status?.canSkip != true)
                    .playerKey(.leftArrow)
                button(isWanted ? "Pause" : "Play", isWanted ? "pause.fill" : "play.fill", 29) {
                    press(isWanted ? .pause : .play)
                }
                .playerKey(.space)
                button("Skip forward 10 seconds", "goforward.10", 21) { press(.skip(Self.skip)) }
                    .disabled(playback.status?.canSkip != true)
                    .playerKey(.rightArrow)
                button("Next", "forward.end.fill", 14) { press(.next) }
                    .disabled(playback.status?.canGoNext != true)
            }
        }
        .buttonStyle(.plain)
        .frame(maxWidth: 420)
        .padding(.horizontal, 24)
        .padding(.vertical, 4)
        .frame(maxWidth: .infinity)
        .background(.bar)
        .overlay(alignment: .top) {
            // Above the bar and not in it, or the text would move at every tapped word.
            PreparingSpeech(isShown: controlsSound && player.held.preparesSpeech)
                .alignmentGuide(.top) { $0[.bottom] + 12 }
        }
    }

    private func button(_ name: LocalizedStringKey, _ symbol: String, _ size: CGFloat, _ act: @escaping () -> Void) -> some View {
        Button(action: act) {
            Image(systemName: symbol)
                .font(.system(size: size, weight: .medium))
                .frame(minWidth: 44, maxWidth: 60, minHeight: 44)
                .contentShape(.rect)
        }
        .accessibilityLabel(name)
    }
}

extension View {
    @ViewBuilder fileprivate func playerKey(_ key: KeyEquivalent) -> some View {
        #if os(macOS)
            keyboardShortcut(key, modifiers: [])
        #else
            self
        #endif
    }

    /// Asks before Next or Previous leaves a chapter the user is in, in the window where the button is.
    func asksToLeaveChapter(_ playback: ReaderPlayback, player: PlayerModel) -> some View {
        let question = player.held.question.flatMap { $0.from == .reader(playback.id) ? $0 : nil }
        let isBack = question?.direction == .backward
        return confirmationDialog(
            isBack ? "Go to the previous chapter?" : "Go to the next chapter?",
            isPresented: Binding { question != nil } set: { if !$0 { playback.press(.decline) } },
            titleVisibility: .visible
        ) {
            Button(isBack ? "Go to the Previous Chapter" : "Go to the Next Chapter") { playback.press(.confirm) }
            Button("Stay Here", role: .cancel) {}
        } message: {
            Text("It starts from the beginning. You have already gone through part of this chapter.")
        }
    }
}

/// What the user has to know of the sound, in the bar of a reader and in the mini player.
struct PlayerMessages: View {
    let held: PlayerModel.Held

    var body: some View {
        ForEach(held.messages, id: \.text) { message in
            Text(message.text).font(.caption).foregroundStyle(message.isFailure ? .red : .orange).lineLimit(2)
        }
    }
}

/// Offers the model that the voice waits for.
struct MissingModel: View {
    let held: PlayerModel.Held
    @Environment(ModelsModel.self) private var models: ModelsModel?

    var body: some View {
        if held.state == .waiting(.model), let models, models.facts.names.contains("phonon") {
            ModelRow(name: "phonon", models: models).font(.subheadline)
        }
    }
}

/// Only when it takes long enough to be asked about.
private struct PreparingSpeech: View {
    let isShown: Bool
    @State private var isLate = false

    var body: some View {
        ZStack {
            if isShown, isLate {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small).accessibilityHidden(true)
                    Text("Preparing speech…")
                }
                .font(.subheadline.weight(.medium))
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .glassEffect(in: .rect(cornerRadius: 20))
            }
        }
        .allowsHitTesting(false)
        .task(id: isShown) {
            isLate = false
            guard isShown, (try? await Task.sleep(for: .milliseconds(400))) != nil else { return }
            isLate = true
        }
    }
}

/// A view of its own that is made anew only for another rate: an open menu closes when what it hangs on is made again.
private struct RateMenu: View, Equatable {
    let rate: Double
    let choose: (Double) -> Void

    nonisolated static func == (one: Self, other: Self) -> Bool { one.rate == other.rate }

    var body: some View {
        #if os(iOS)
        // Keep the value visible while the system animates the menu label away.
        ZStack {
            Text("\(1.25.formatted())×").hidden()
            Text("\(rate.formatted())×")
        }
        .fixedSize()
        .frame(minWidth: 44, minHeight: 32)
        .accessibilityHidden(true)
        .overlay {
            Menu { choices } label: {
                Color.clear.contentShape(Rectangle())
            }
            .accessibilityLabel("Playback Speed")
            .accessibilityValue("\(rate.formatted())×")
        }
        #else
        Menu("\(rate.formatted())×") { choices }
            .menuIndicator(.hidden)
            .fixedSize()
            .accessibilityLabel("Playback Speed")
            .accessibilityValue("\(rate.formatted())×")
        #endif
    }

    private var choices: some View {
        Picker("Playback Speed", selection: Binding { rate } set: { choose($0) }) {
            ForEach([0.7, 0.8, 0.9, 1, 1.25, 1.5, 1.75], id: \.self) { Text("\($0.formatted())×").tag($0) }
        }
        .pickerStyle(.inline)
    }
}

struct ScrubPosition {
    private let initial: Double
    private let travel: CGFloat
    private let grabbedThumb: Bool
    private(set) var preview: Double

    init(start: CGFloat, progress: Double, width: CGFloat, thumb: CGFloat) {
        travel = max(1, width - thumb)
        grabbedThumb = abs(start - (thumb / 2 + progress * travel)) <= thumb / 2
        initial = grabbedThumb ? progress : (start - thumb / 2) / travel
        preview = min(1, max(0, initial))
    }

    mutating func update(translation: CGFloat) {
        preview = target(translation: translation) ?? initial
    }

    func target(translation: CGFloat) -> Double? {
        guard !grabbedThumb || translation != 0 else { return nil }
        return min(1, max(0, initial + translation / travel))
    }
}

/// The only part that reads the time, which goes on 20 times a second. The bar around it must not be made anew each time.
private struct PlayerProgress: View {
    let playback: ReaderPlayback
    let hasAudio: Bool
    let seek: @MainActor @Sendable (Double) -> Void
    @AppStorage("showsRemainingTime") private var showsRemaining = false
    /// Where the user holds the slider.
    @GestureState private var scrub: ScrubPosition?

    var body: some View {
        let progress = playback.progress
        let dragged = scrub?.preview
        let share = dragged ?? progress.share
        HStack(spacing: 10) {
            if let duration = progress.duration {
                let seconds = dragged.map { $0 * duration } ?? progress.seconds
                Text(Self.time(seconds))
                track(value: share)
                Button(showsRemaining ? "−" + Self.time((duration - seconds).rounded(.up)) : Self.time(duration)) {
                    showsRemaining.toggle()
                }
                .accessibilityLabel(showsRemaining ? "Remaining time" : "Total time")
            } else if hasAudio {
                Text(Self.time(progress.seconds))
                track(value: share)
                Text("––:––")
            } else {
                track(value: share)
                ZStack(alignment: .trailing) {
                    Text(1.0, format: .percent).hidden()
                    Text(share, format: .percent.precision(.fractionLength(0)))
                }
            }
        }
    }

    // The gesture owns the preview. A cancellation discards it, and release uses the
    // final pointer location even when there was no intervening SwiftUI update.
    private func track(value: Double) -> some View {
        #if os(iOS)
            let grabWidth: CGFloat = 24
        #else
            let grabWidth: CGFloat = 14
        #endif
        let thickness: CGFloat = 4
        let diameter = thickness + 2
        return GeometryReader { geometry in
            let width = geometry.size.width
            let travel = max(0, width - grabWidth)
            let x = travel * value
            ZStack(alignment: .leading) {
                Capsule().fill(.primary.opacity(0.18))
                    .frame(width: travel + thickness, height: thickness)
                Capsule().fill(Color.accentColor)
                    .frame(width: x + thickness, height: thickness)
                Circle().fill(Color.accentColor)
                    .frame(width: diameter, height: diameter)
                    .offset(x: x - (diameter - thickness) / 2)
            }
            .frame(width: width, height: geometry.size.height)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .updating($scrub) { event, state, _ in
                        if state == nil {
                            state = ScrubPosition(
                                start: event.startLocation.x, progress: value, width: width, thumb: grabWidth)
                        }
                        state?.update(translation: event.translation.width)
                    }
                    .onEnded { event in
                        let drag =
                            scrub
                            ?? ScrubPosition(
                                start: event.startLocation.x, progress: value, width: width, thumb: grabWidth)
                        if let target = drag.target(translation: event.translation.width) {
                            seek(target)
                        }
                    }
            )
        }
        .accessibilityRepresentation {
            Slider(value: Binding(get: { value }, set: seek))
                .accessibilityLabel("Chapter progress")
        }
    }

    static func time(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds > 0 else { return "00:00" }
        let all = Int(seconds)
        let (hours, minutes, rest) = (all / 3600, all % 3600 / 60, all % 60)
        return hours > 0 ? String(format: "%d:%02d:%02d", hours, minutes, rest) : String(format: "%02d:%02d", minutes, rest)
    }
}

extension PlayerModel.Held {
    /// Why it does not play, and what was passed over since it could not be played.
    var messages: [(text: String, isFailure: Bool)] {
        // `WaitingRecording` says more of a file.
        [state == .waiting(.file) ? nil : notice, skipped.map { ("Skipped “\($0)”: the audio can't be played", false) }].compactMap(\.self)
    }

    /// Why it does not play.
    var notice: (text: String, isFailure: Bool)? {
        switch state {
        case .waiting(.model): ("The voice is not on this device yet", false)
        case .waiting(.noText): ("There is no text to speak here", false)
        case .waiting(.file): ("Its recording is not aligned yet", false)
        case .waiting(.missing): ("Its audio is not on this device", false)
        case .waiting(.freed): ("Its audio was removed from this device", false)
        case .failed(.noAudio): ("The audio file is missing", true)
        case .failed(.unplayable): ("The audio can't be played", true)
        case .failed(.library(let reason)): ("The library cannot be read: \(reason)", true)
        case .idle, .preparing, .playing, .paused, .finished: nil
        }
    }
}
