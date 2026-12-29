import AVFoundation
import KoroBindings
import Testing

@testable import Koro

@MainActor private final class FakeSession: SoundSession {
    var happened: (PlayerEvent) -> Void = { _ in }
    var waiting: [(Bool) -> Void] = []
    func activate(_ done: @escaping (Bool) -> Void) { waiting.append(done) }
    func deactivate() {}
}

@MainActor private final class FakeBackground: BackgroundTime {
    var expires: (@MainActor @Sendable () -> Void)?
    var log: [String] = []
    func hold(_ expires: @escaping @MainActor @Sendable () -> Void) {
        guard self.expires == nil else { return }
        self.expires = expires
        log.append("hold")
    }
    func letGo() {
        guard expires != nil else { return }
        expires = nil
        log.append("let go")
    }
}

/// What the system does with the sound of the app.
@MainActor @Suite(.serialized, .timeLimit(.minutes(1))) final class AudioSessionTests {
    private let session = FakeSession()
    private let sound: SystemSound
    private let file = URL.temporaryDirectory.appending(path: "\(UUID().uuidString).wav")
    private var reports: [SoundReport] = []

    init() throws {
        sound = SystemSound(FakePlayer(), session: session, isMuted: true)
        sound.report = { [weak self] in self?.reports.append($1) }
        let format = AVAudioFormat(standardFormatWithSampleRate: 8000, channels: 1)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 40_000)!
        buffer.frameLength = buffer.frameCapacity
        try AVAudioFile(forWriting: file, settings: format.settings).write(from: buffer)
    }

    deinit { try? FileManager.default.removeItem(at: file) }

    private func command(_ number: UInt64, _ action: PlayerAction) { sound.carryOut(PlayerCommand(number: number, action: action)) }

    /// Plays the file, and gives the player of the system once it sounds.
    private func playing(from start: Double = 0) async throws -> AVPlayer {
        command(1, .activate)
        command(2, .load(file: file.path, start: start, rate: 1.5, plays: true, prepared: nil))
        let player = try #require(sound.loaded as? LoadedFile).player
        for _ in 0..<500 where player.rate == 0 { try await Task.sleep(for: .milliseconds(10)) }
        try #require(player.rate == 1.5)
        return player
    }

    @Test func whatWasStoppedMeanwhileStartsAgain() async throws {
        let player = try await playing()
        player.pause()
        session.waiting[0](true)
        #expect(player.rate == 1.5 && reports.last == .activated)
    }

    @Test func aLateActivationUndoesNoPause() async throws {
        let player = try await playing()
        command(3, .stop)
        session.waiting[0](true)
        #expect(player.rate == 0)
    }

    @Test func onlyTheLastActivationCounts() async throws {
        let player = try await playing()
        command(3, .activate)
        player.pause()
        session.waiting[0](true)
        #expect(player.rate == 0)
        session.waiting[1](false)
        #expect(player.rate == 0 && reports.last == .activationFailed)
        command(4, .activate)
        command(5, .deactivate)
        session.waiting[2](true)
        #expect(player.rate == 0)
    }

    @Test func whatIsOverStaysSo() async throws {
        let player = try await playing(from: 4.5)
        for _ in 0..<500 where !reports.contains(.ended) { try await Task.sleep(for: .milliseconds(10)) }
        session.waiting[0](true)
        #expect(player.rate == 0)
        try await Task.sleep(for: .milliseconds(200))
        #expect(reports.count { $0 == .ended } == 1)
    }

    /// The core hears of it later, and until then nothing may go on through the speaker.
    @Test(arguments: [PlayerEvent.outputLost, .interruptionBegan]) func itStopsBeforeTheCoreSaysSo(_ event: PlayerEvent) async throws {
        var told: [PlayerEvent] = []
        sound.happened = { told.append($0) }
        let player = try await playing()
        session.happened(event)
        #expect(player.rate == 0 && told == [event])
        session.waiting[0](true)
        #expect(player.rate == 0)
        command(3, .start)
        #expect(player.rate == 1.5)
        session.happened(.interruptionEnded(resumes: true))
        #expect(player.rate == 1.5)
    }

    @Test func whatHappensReachesTheCore() async {
        let player = FakePlayer()
        let model = PlayerModel(player, sound: sound)
        session.happened(.interruptionBegan)
        session.happened(.interruptionEnded(resumes: true))
        session.happened(.outputLost)
        await model.settle()
        #expect(player.calls.asked.suffix(3) == [.interruptionBegan, .interruptionEnded(resumes: true), .outputLost])
    }

    // MARK: - While speech is prepared

    private func show(_ state: PlayerState, _ player: FakePlayer, _ model: PlayerModel) async {
        player.calls.answer { _ in
            var shown = PlayerShown.sample("a")
            shown.state = state
            return PlayerAnswer(commands: [], shown: shown, stores: false, wantsSpeech: false)
        }
        model.send(.cameToFront)
        await model.settle()
    }

    @Test func theAppStaysAwakeUntilItSounds() async {
        let (player, background) = (FakePlayer(), FakeBackground())
        let model = PlayerModel(player, sound: FakeSound(), background: background)
        await show(.waiting(.model), player, model)
        #expect(background.log.isEmpty)
        await show(.preparing, player, model)
        await show(.preparing, player, model)
        #expect(background.log == ["hold"])
        await show(.playing, player, model)
        #expect(background.log == ["hold", "let go"])
    }

    @Test func itPausesWhenTheSystemWaitsNoLonger() async {
        let (player, background) = (FakePlayer(), FakeBackground())
        let model = PlayerModel(player, sound: FakeSound(), background: background)
        await show(.preparing, player, model)
        player.calls.answer { _ in PlayerAnswer(commands: [], shown: nil, stores: false, wantsSpeech: false) }
        background.expires?()
        #expect(background.log == ["hold", "let go"], "the system ends an app that still holds it")
        await model.settle()
        #expect(player.calls.asked.last == .button(from: .system, button: .pause))
    }

    #if os(iOS)
        @Test func headphonesThatGoAreALostOutput() async throws {
            let session = AudioSession()
            var events: [PlayerEvent] = []
            session.happened = { events.append($0) }
            for reason in [AVAudioSession.RouteChangeReason.newDeviceAvailable, .oldDeviceUnavailable, .categoryChange] {
                NotificationCenter.default.post(
                    name: AVAudioSession.routeChangeNotification, object: AVAudioSession.sharedInstance(),
                    userInfo: [AVAudioSessionRouteChangeReasonKey: reason.rawValue])
            }
            try await Task.sleep(for: .milliseconds(100))
            #expect(events == [.outputLost])
            #expect(AudioSession.event(of: .routeDisconnected) == .outputLost)
            #expect(AudioSession.event(of: .default) == .interruptionBegan)
        }
    #endif
}
