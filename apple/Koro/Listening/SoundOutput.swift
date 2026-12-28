import AVFoundation
import KoroBindings

/// Does what the core says with the sound, and tells what came of it. A report has the number of the command it is about.
protocol SoundOutput: AnyObject {
    var report: (UInt64, SoundReport) -> Void { get set }
    /// Calls back once the core has dealt with all reports so far.
    var settle: (@escaping @MainActor () -> Void) -> Void { get set }
    /// Tells what the system does with the sound of all apps: an interruption, or an output that is gone.
    var happened: (PlayerEvent) -> Void { get set }
    func carryOut(_ command: PlayerCommand)
}

/// What is loaded: a file or speech. After `end` it says nothing any more.
protocol LoadedSound: AnyObject {
    var plays: Bool { get set }
    var rate: Float { get set }
    func seek(to seconds: Double, plays: Bool, number: UInt64)
    /// The audio session is there. Letting go of it a moment before can have stopped the sound, which starts again if it should play.
    func goOn()
    func end()
}

/// Sounds files and speech with the system. It decides nothing: what sounds, from where and what comes next are commands.
final class SystemSound: SoundOutput {
    var report: (UInt64, SoundReport) -> Void = { _, _ in }
    var settle: (@escaping @MainActor () -> Void) -> Void = { _ in }
    var happened: (PlayerEvent) -> Void = { _ in }

    private let core: any KoroPlayerProtocol
    private let maker: SpeechMaker
    /// Once something was spoken.
    private var engine: SpeechEngine?
    private(set) var loaded: (any LoadedSound)?
    private var prepared: PreparedFile?
    /// The tests hear nothing: `-mutesSound YES`.
    private let isMuted: Bool
    private let session: any SoundSession
    /// The number of the last `Activate`, until the session is let go.
    private var activation: UInt64?

    init(
        _ core: any KoroPlayerProtocol, session: any SoundSession = AudioSession(),
        isMuted: Bool = UserDefaults.standard.bool(forKey: "mutesSound")
    ) {
        (self.core, self.session, self.isMuted) = (core, session, isMuted)
        maker = SpeechMaker(core)
        session.happened = { [weak self] event in
            // The core says so too, but only once it has heard of it. Until then speech would start its engine again, on the speaker.
            if event == .outputLost || event == .interruptionBegan { self?.loaded?.plays = false }
            self?.happened(event)
        }
    }

    func carryOut(_ command: PlayerCommand) {
        let number = command.number
        switch command.action {
        case .load(let file, let start, let rate, let plays, let taken):
            loaded?.end()
            let ready = prepared?.number == taken ? prepared?.take() : nil
            if ready != nil { prepared = nil }
            loaded = LoadedFile(
                number, ready ?? Self.player(of: file), start: start, rate: Float(rate), plays: plays, isMuted: isMuted
            ) { [weak self] in self?.report($0, $1) }
        case .speak(let rate, let plays):
            loaded?.end()
            loaded = nil
            do {
                let engine = try engine ?? SpeechEngine(isMuted: isMuted)
                self.engine = engine
                loaded = LoadedSpeech(number, engine, rate: Float(rate), plays: plays) { [core] in
                    core.take(number: number, from: $0, count: $1)
                } report: { [weak self] in self?.report($0, $1) } settle: { [weak self] in self?.settle($0) }
            } catch {
                logger.error("speech cannot sound: \(error, privacy: .public)")
                report(number, .failed)
            }
        case .make: maker.make(number) { [weak self] in self?.report($0, $1) }
        case .start: loaded?.plays = true
        case .stop: loaded?.plays = false
        case .seek(let seconds, let plays): loaded?.seek(to: seconds, plays: plays, number: number)
        case .setRate(let rate): loaded?.rate = Float(rate)
        case .unload:
            loaded?.end()
            loaded = nil
        case .prepare(let file):
            prepared = PreparedFile(number, Self.player(of: file)) { [weak self] in self?.report(number, $0) }
        case .dropPrepared: prepared = nil
        case .activate:
            activation = number
            session.activate { [weak self] isActive in
                guard let self else { return }
                if isActive, activation == number { loaded?.goOn() }
                report(number, isActive ? .activated : .activationFailed)
            }
        case .deactivate:
            activation = nil
            session.deactivate()
        }
    }

    /// Without the exact times a place in a file of variable bit rate is seconds beside the word.
    private static func player(of file: String) -> AVPlayer {
        let asset = AVURLAsset(url: URL(filePath: file), options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        return AVPlayer(playerItem: AVPlayerItem(asset: asset))
    }
}

final class LoadedFile: LoadedSound {
    var plays: Bool { didSet { if plays != oldValue { apply() } } }
    var rate: Float { didSet { apply() } }

    private let number: UInt64
    let player: AVPlayer
    private let report: (UInt64, SoundReport) -> Void
    private var isLoaded = false
    /// The number of the last seek, until it is done.
    private var seeking: UInt64?
    /// Where it starts, and the number of the seek that said so, if one did before it was loaded.
    private var start: (seconds: Double, number: UInt64?)
    private var hasMoved = false
    /// It has played to its end, and nobody sought another place since.
    private var isOver = false
    private var status: NSKeyValueObservation?
    private var times: Any?
    private var notifications: [any NSObjectProtocol] = []

    init(
        _ number: UInt64, _ player: AVPlayer, start: Double, rate: Float, plays: Bool, isMuted: Bool,
        report: @escaping (UInt64, SoundReport) -> Void
    ) {
        (self.number, self.player, self.rate, self.plays, self.report) = (number, player, rate, plays, report)
        self.start = (start, nil)
        player.isMuted = isMuted
        // It is a file: there is nothing to wait for.
        player.automaticallyWaitsToMinimizeStalling = false
        guard let item = player.currentItem else { return }
        // Also at once: one that was prepared is ready already.
        status = item.observe(\.status, options: .initial) { [weak self] _, _ in
            DispatchQueue.main.async { self?.statusChanged() }
        }
        observe(AVPlayerItem.didPlayToEndTimeNotification, of: item) {
            $0.isOver = true
            $0.report($0.number, .ended)
        }
        observe(AVPlayerItem.failedToPlayToEndTimeNotification, of: item) { $0.fail() }
    }

    func end() {
        status = nil
        if let times { player.removeTimeObserver(times) }
        times = nil
        notifications.forEach(NotificationCenter.default.removeObserver)
        notifications = []
        player.pause()
        hasEnded = true
    }
    private var hasEnded = false

    private func observe(_ name: Notification.Name, of item: AVPlayerItem, _ act: @escaping @MainActor (LoadedFile) -> Void) {
        notifications.append(
            NotificationCenter.default.addObserver(forName: name, object: item, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { if let self, !self.hasEnded { act(self) } }
            })
    }

    private func fail() {
        guard !hasEnded else { return }
        end()
        report(number, .failed)
    }

    private func statusChanged() {
        guard !hasEnded, let item = player.currentItem else { return }
        switch item.status {
        case .readyToPlay: if status != nil { ready(item) }
        case .failed: fail()
        default: break
        }
    }

    private func ready(_ item: AVPlayerItem) {
        status = nil
        goToStart(item)
    }

    /// It is loaded once it is at its start, so that no time from before that is told.
    private func goToStart(_ item: AVPlayerItem) {
        let start = start
        let done = { [weak self] in
            guard let self, !hasEnded else { return }
            // Another place was asked for meanwhile.
            guard start == self.start else { return goToStart(item) }
            isLoaded = true
            let duration = item.duration.seconds
            report(number, .loaded(duration.isFinite ? duration : nil))
            if let seek = start.number { report(seek, .sought) }
            listen()
            apply()
        }
        // It is at the beginning by itself, unless an earlier start was sought.
        guard start.seconds > 0 || hasMoved else { return done() }
        hasMoved = true
        move(to: start.seconds) { _ in done() }
    }

    private func listen() {
        let interval = CMTime(seconds: 0.05, preferredTimescale: 600)
        times = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] time in
            MainActor.assumeIsolated {
                guard let self, !self.hasEnded, time.seconds.isFinite else { return }
                self.report(self.number, .time(time.seconds))
            }
        }
    }

    private func apply() {
        guard isLoaded, !hasEnded else { return }
        // Paused, it could sound from the old place for a moment.
        if plays, seeking != nil, player.rate == 0 { return }
        if plays {
            player.defaultRate = rate
            player.rate = rate
        } else {
            player.pause()
        }
    }

    func goOn() { if plays, !isOver, player.rate == 0 { apply() } }

    func seek(to seconds: Double, plays: Bool, number: UInt64) {
        isOver = false
        guard isLoaded else {
            start = (seconds, number)
            self.plays = plays
            return
        }
        seeking = number
        move(to: seconds) { [weak self] isDone in
            guard let self, !hasEnded, seeking == number else { return }
            seeking = nil
            apply()
            if isDone { report(number, .sought) }
        }
        self.plays = plays
    }

    private func move(to seconds: Double, _ done: @escaping @MainActor (Bool) -> Void) {
        let time = CMTime(seconds: seconds, preferredTimescale: 600)
        player.seek(to: time, toleranceBefore: .zero, toleranceAfter: .zero) { isDone in
            DispatchQueue.main.async { done(isDone) }
        }
    }
}

/// The next chapter, read ahead of its turn.
private final class PreparedFile {
    let number: UInt64
    private let player: AVPlayer
    private var status: NSKeyValueObservation?

    init(_ number: UInt64, _ player: AVPlayer, report: @escaping @MainActor (SoundReport) -> Void) {
        (self.number, self.player) = (number, player)
        status = player.currentItem?.observe(\.status, options: .initial) { [weak self] _, _ in
            DispatchQueue.main.async {
                guard let self, self.status != nil else { return }
                switch self.player.currentItem?.status {
                case .readyToPlay?: report(.prepared)
                case .failed?: report(.prepareFailed)
                default: return
                }
                self.status = nil
            }
        }
    }

    func take() -> AVPlayer {
        status = nil
        return player
    }
}
