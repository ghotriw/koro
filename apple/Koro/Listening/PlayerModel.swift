import KoroBindings
import SwiftUI

/// What plays, for the screens. The core decides: this takes events to it one after the other, and its commands to the sound.
///
/// What it shows comes 20 times a second. It is kept in parts, so that a view hears only of what it shows.
@Observable
final class PlayerModel {
    /// What the player holds, without the time.
    struct Held: Equatable {
        var state = PlayerState.idle
        var entry: String?
        var title = ""
        var folder: String?
        /// The button is Pause, also while it loads.
        var isWanted = false
        /// It was only opened: no mini player.
        var isPreview = false
        var question: PlayerQuestion?
        var skipped: String?
        var rate = 1.0
        /// The engine works, and nothing can sound yet.
        var preparesSpeech = false

        /// The entry, when the user wants to hear it and its chosen file is not aligned yet.
        var awaitedFile: String? { isWanted && state == .waiting(.file) ? entry : nil }
    }

    private(set) var held = Held()
    private(set) var voice = firstVoice
    /// The one that is spoken, or where the sound rests.
    private(set) var word: SpokenWord?

    /// Asked to store what was noted, when there is something.
    @ObservationIgnored var store: () -> Void = {}
    /// Told all that is shown, also the time: for the lock screen.
    @ObservationIgnored var told: (PlayerShown) -> Void = { _ in }
    /// Speech is made for nobody any more, and other work can have the engine.
    @ObservationIgnored var speechEnded: () -> Void = {}
    /// Told the entry that begins to wait for its chosen file, which the user wants to hear.
    @ObservationIgnored var wantsFile: (String) -> Void = { _ in }
    @ObservationIgnored private var wantsSpeech = false
    @ObservationIgnored private let background: (any BackgroundTime)?
    @ObservationIgnored private let core: any KoroPlayerProtocol
    @ObservationIgnored private let sound: any SoundOutput
    /// One event at a time. The core reads the library for it, so not on the main thread.
    @ObservationIgnored private let events = DispatchQueue(label: "ghotriw.Koro.events", qos: .userInitiated)
    @ObservationIgnored private var readers: [Weak] = []

    private struct Weak { weak var reader: ReaderPlayback? }

    init(_ core: any KoroPlayerProtocol, sound: any SoundOutput, background: (any BackgroundTime)? = nil) {
        (self.core, self.sound, self.background) = (core, sound, background)
        sound.report = { [weak self] in self?.send(.sound(number: $0, report: $1)) }
        sound.happened = { [weak self] in self?.send($0) }
        sound.settle = { [weak self] in self?.settle($0) }
        let rate = UserDefaults.standard.double(forKey: Self.rateKey)
        if rate > 0 { send(.button(from: .system, button: .setRate(rate))) }
        let settings = UserDefaults.standard
        voice = Speech(
            voice: settings.string(forKey: Self.voiceKey) ?? Self.firstVoice.voice,
            speed: settings.object(forKey: Self.speedKey) as? Double ?? Self.firstVoice.speed)
        if voice != Self.firstVoice { send(.voiceChosen(voice)) }
        send(.launched)
    }

    private static let rateKey = "playbackRate"
    private static let voiceKey = "voice"
    private static let speedKey = "voiceSpeed"
    /// The one the core begins with.
    private static let firstVoice = Speech(voice: "phonon:Teddy", speed: 1)

    /// The voice of the app, for what has none of its own.
    func choose(_ voice: Speech) {
        guard voice != self.voice else { return }
        self.voice = voice
        UserDefaults.standard.set(voice.voice, forKey: Self.voiceKey)
        UserDefaults.standard.set(voice.speed, forKey: Self.speedKey)
        send(.voiceChosen(voice))
    }

    // MARK: - Events

    /// Not from inside an answer: the queue keeps their order, and the main queue that of the answers.
    func send(_ event: PlayerEvent) {
        events.async { [core] in
            let answer = core.handle(event: event)
            DispatchQueue.main.async { self.take(answer) }
        }
    }

    /// A button. What the user has just read comes first, since Play starts there.
    func press(_ button: PlayerButton, from source: ButtonSource) {
        if case .setRate(let rate) = button { UserDefaults.standard.set(rate, forKey: Self.rateKey) }
        tellPlaces()
        send(.button(from: source, button: button))
    }

    /// Every reader tells a place it still waits with, for the text to be still.
    func tellPlaces() { for entry in readers { entry.reader?.tellPlace() } }

    /// Waits until the core has all events so far, and their answers are taken.
    func settle() async {
        await withCheckedContinuation { continuation in settle { continuation.resume() } }
    }

    private func settle(_ done: @escaping @MainActor () -> Void) {
        events.async { DispatchQueue.main.async { done() } }
    }

    private func take(_ answer: PlayerAnswer) {
        for command in answer.commands { sound.carryOut(command) }
        if let shown = answer.shown { show(shown) }
        if answer.stores { store() }
        if wantsSpeech, !answer.wantsSpeech { speechEnded() }
        wantsSpeech = answer.wantsSpeech
    }

    private func show(_ shown: PlayerShown) {
        stayAwake(shown.state == .preparing)
        let now = Held(shown)
        let awaited = now.awaitedFile
        if let awaited, awaited != held.awaitedFile { wantsFile(awaited) }
        if now != held { held = now }
        if shown.word != word { word = shown.word }
        readers.removeAll { $0.reader == nil }
        for one in shown.readers { readers.first { $0.reader?.id == one.reader }?.reader?.show(one) }
        told(shown)
    }

    /// The system lets the app run while it sounds, but not while speech is made and nothing sounds yet.
    private func stayAwake(_ prepares: Bool) {
        guard prepares else { background?.letGo(); return }
        background?.hold { [weak self] in
            // Else the lock screen would say that it plays, and the engine would go on whenever the system lets it.
            self?.press(.pause, from: .system)
            // At once: the system ends an app that still holds it. If it sleeps before the core has paused, that comes when it wakes.
            self?.background?.letGo()
        }
    }

    // MARK: - Readers

    /// Registers a reader. It is closed when the last one who holds it lets go.
    func reader() -> ReaderPlayback {
        let reader = ReaderPlayback(self)
        readers.append(Weak(reader: reader))
        return reader
    }
}

extension PlayerModel.Held {
    init(_ shown: PlayerShown) {
        self.init(
            state: shown.state, entry: shown.entry, title: shown.title, folder: shown.folder, isWanted: shown.isWanted,
            isPreview: shown.isPreview, question: shown.question, skipped: shown.skipped, rate: shown.rate,
            preparesSpeech: shown.state == .preparing && !shown.canSeek)
    }
}

/// What the player says to one open reader.
@Observable
final class ReaderPlayback {
    /// Without the time.
    struct Status: Equatable {
        var follows: Bool
        var isAway: Bool
        /// What the bar controls.
        var entry: String
        var controlsSound: Bool
        /// The button is Pause.
        var isWanted: Bool
        /// Else the bar moves in the text.
        var hasAudio: Bool
        var canSkip: Bool
        var canGoNext: Bool
        var canGoPrevious: Bool
    }

    struct Progress: Equatable {
        var seconds = 0.0
        var duration: Double?
        var share = 0.0
    }

    let id: UInt64
    /// None until the core knows the reader.
    private(set) var status: Status?
    private(set) var progress = Progress()
    /// Where the text goes with the sound; none when it stays.
    @ObservationIgnored private(set) var along: SpokenWord?
    /// Where the text has to go. Another number goes there.
    @ObservationIgnored private(set) var go: ReaderMove?
    /// Told after each answer that shows something else.
    @ObservationIgnored var changed: () -> Void = {}
    /// Tells the place that was read, if that is still to come.
    @ObservationIgnored var tellPlace: () -> Void = {}
    @ObservationIgnored private let player: PlayerModel
    private static var last: UInt64 = 0

    fileprivate init(_ player: PlayerModel) {
        Self.last += 1
        id = Self.last
        self.player = player
    }

    isolated deinit { player.send(.reader(reader: id, event: .closed)) }

    func send(_ event: ReaderEvent) { player.send(.reader(reader: id, event: event)) }

    func press(_ button: PlayerButton) { player.press(button, from: .reader(id)) }

    fileprivate func show(_ shown: ShownReader) {
        let now = Status(
            follows: shown.follows, isAway: shown.isAway, entry: shown.entry, controlsSound: shown.controlsSound,
            isWanted: shown.isWanted, hasAudio: shown.hasAudio, canSkip: shown.canSkip, canGoNext: shown.canGoNext,
            canGoPrevious: shown.canGoPrevious)
        let isOther = now != status
        if isOther { status = now }
        let new = Progress(seconds: shown.seconds, duration: shown.duration, share: shown.share)
        // While the sound goes on the bar would move by less than anybody sees.
        let isSmall = abs(new.seconds - progress.seconds) < 0.25 && new.duration == progress.duration && !isOther
        if new != progress, !(isSmall && now.isWanted && now.hasAudio) { progress = new }
        along = shown.along
        go = shown.go
        changed()
    }
}
