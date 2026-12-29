import Foundation
import KoroBindings
import Synchronization
import Testing

@testable import Koro

/// A player whose speech is made as a test says: silence, from a place on.
private final class Speaking: KoroPlayerProtocol {
    struct State {
        /// Where the user is, in seconds, and up to where sound is made.
        var start = 0.0
        var made = 0.0
        var isOver = false
        /// Then it gives nothing before there is enough.
        var ranDry = false
        var makes: [UInt64] = []
        var makeFails = false
        /// How long the next ones take, in seconds.
        var makeTakes: [Double] = []
        var wasOnMain = false
        var unloads = 0
        /// So often speech is still wanted.
        var refusals = 0
    }

    let state = Mutex(State())

    func handle(event: PlayerEvent) -> PlayerAnswer { PlayerAnswer(commands: [], shown: nil, stores: false, wantsSpeech: false) }
    func store() throws {}

    func make(number: UInt64) throws {
        Thread.sleep(forTimeInterval: state.withLock { $0.makeTakes.isEmpty ? 0 : $0.makeTakes.removeFirst() })
        try state.withLock {
            $0.makes.append(number)
            $0.wasOnMain = $0.wasOnMain || Thread.isMainThread
            if $0.makeFails { throw Broken() }
        }
    }

    func take(number: UInt64, from: UInt64?, count: UInt32) -> SpeechSound {
        state.withLock { state in
            let end = UInt64(state.made * 24_000)
            let from = from ?? UInt64(state.start * 24_000)
            guard from < end else { return state.isOver ? .end : .notYet }
            if state.ranDry, !state.isOver, end - from < 72_000 { return .notYet }
            state.ranDry = false
            return .samples(start: from, samples: Data(count: Int(min(end - from, UInt64(count))) * 4))
        }
    }

    func unloadModel() -> Bool {
        state.withLock {
            $0.unloads += 1
            return $0.unloads > $0.refusals
        }
    }
}

/// The part of the system that sounds samples does what the machine of the core takes for granted. Nothing is heard.
@MainActor @Suite(.serialized, .timeLimit(.minutes(1))) final class SpeechSoundTests {
    private let core = Speaking()
    private let sound: SystemSound
    private var reports: [(number: UInt64, report: SoundReport)] = []

    init() {
        sound = SystemSound(core, isMuted: true)
        sound.report = { [weak self] in self?.reports.append(($0, $1)) }
        // It hears of a report later, on a thread of its own, and nothing else is waited for here.
        sound.settle = { [core] done in
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                core.state.withLock { $0.ranDry = true }
                done()
            }
        }
    }

    private func command(_ number: UInt64, _ action: PlayerAction) { sound.carryOut(PlayerCommand(number: number, action: action)) }

    private func made(_ seconds: Double, isOver: Bool = false) { core.state.withLock { ($0.made, $0.isOver) = (seconds, isOver) } }

    @discardableResult
    private func wait(_ number: UInt64, after start: Int = 0, _ matches: (SoundReport) -> Bool) async throws -> Int {
        for _ in 0..<500 {
            let found = reports.indices.first { $0 >= start && reports[$0].number == number && matches(reports[$0].report) }
            if let found { return found }
            try await Task.sleep(for: .milliseconds(10))
        }
        Issue.record("\(number) was not told: \(reports)")
        throw CancellationError()
    }

    @discardableResult
    private func waitForTime(_ number: UInt64 = 1, after start: Int = 0, _ matches: (Double) -> Bool) async throws -> Int {
        try await wait(number, after: start) { if case .time(let seconds) = $0 { matches(seconds) } else { false } }
    }

    private var times: [Double] { reports.compactMap { if case .time(let seconds) = $0.report { seconds } else { nil } } }

    private func count(_ report: SoundReport) -> Int { reports.count { $0.report == report } }

    @Test func itBeginsWhereTheUserIsOnceThereIsSound() async throws {
        core.state.withLock { $0.start = 3 }
        command(1, .speak(rate: 1, plays: true))
        try await Task.sleep(for: .milliseconds(200))
        #expect(reports.isEmpty)
        made(20)
        try await waitForTime { $0 > 3.3 }
        #expect(reports.first?.report == .loaded(nil))
        #expect(times.allSatisfy { $0 >= 3 } && times == times.sorted())
        #expect(count(.ranDry) == 0)
    }

    @Test func pausedItStandsAndGoesOnFromThere() async throws {
        made(20)
        command(1, .speak(rate: 1, plays: true))
        try await waitForTime { $0 > 0.3 }
        command(2, .stop)
        let (last, told) = (times.last!, reports.count)
        try await Task.sleep(for: .milliseconds(300))
        #expect(reports.count == told)
        command(3, .start)
        try await waitForTime(after: told) { $0 > last + 0.2 }
        let first = times.first { $0 >= last }!
        #expect(first - last < 0.2, "\(last) \(times)")
    }

    /// The end of what is there is no end of the text.
    @Test func itRunsDryAndGoesOn() async throws {
        made(0.5)
        command(1, .speak(rate: 1, plays: true))
        let dry = try await wait(1) { $0 == .ranDry }
        #expect(abs(times.last! - 0.5) < 0.1)
        try await Task.sleep(for: .milliseconds(200))
        #expect(reports.count == dry + 1, "it is told once")
        made(20)
        try await waitForTime(after: dry) { $0 > 0.7 }
        #expect(count(.ranDry) == 1 && count(.ended) == 0)
    }

    /// What was dropped by a pause is made again.
    @Test func itSaysSoWhenThereIsNothingToGoOnWith() async throws {
        made(20)
        command(1, .speak(rate: 1, plays: true))
        try await waitForTime { $0 > 0.4 }
        command(2, .stop)
        made(0.2)
        command(3, .start)
        let dry = try await wait(1) { $0 == .ranDry }
        made(20)
        try await waitForTime(after: dry) { $0 > 0.4 }
    }

    /// What is made before the core knows is not enough either.
    @Test func ranDryItWaitsForTheCore() async throws {
        made(0.5)
        command(1, .speak(rate: 1, plays: true))
        let dry = try await wait(1) { $0 == .ranDry }
        made(1)
        try await Task.sleep(for: .milliseconds(1_000))
        #expect(reports.count == dry + 1, "\(reports)")
        made(20)
        try await waitForTime(after: dry) { $0 > 1 }
    }

    @Test func itEndsOnceAndASeekGoesOn() async throws {
        made(0.6, isOver: true)
        command(1, .speak(rate: 1, plays: true))
        let end = try await wait(1) { $0 == .ended }
        #expect(abs(times.last! - 0.6) < 0.1)
        try await Task.sleep(for: .milliseconds(200))
        #expect(reports.count == end + 1)
        command(2, .seek(seconds: 0, plays: true))
        try await waitForTime(after: end) { $0 > 0.1 && $0 < 0.6 }
        try await wait(1, after: end + 1) { $0 == .ended }
        #expect(count(.ranDry) == 0)
    }

    /// Nobody stops what has ended, and an engine that runs keeps the app awake.
    @Test func theEngineRestsWhenNothingSounds() async throws {
        made(0.4, isOver: true)
        let engine = try SpeechEngine(isMuted: true)
        let speech = LoadedSpeech(1, engine, rate: 1, plays: true) { [core] in core.take(number: 1, from: $0, count: $1) }
            report: { [weak self] in self?.reports.append(($0, $1)) } settle: { $0() }
        try await waitForTime { $0 > 0 }
        #expect(engine.isRunning)
        try await wait(1) { $0 == .ended }
        #expect(!engine.isRunning)
        speech.seek(to: 0, plays: true, number: 2)
        #expect(engine.isRunning)
        speech.plays = false
        #expect(!engine.isRunning)
        speech.end()
    }

    /// The core takes an end only from what is loaded.
    @Test func whatMakesNoSoundIsLoadedAndOver() async throws {
        made(0, isOver: true)
        command(1, .speak(rate: 1, plays: true))
        try await wait(1) { $0 == .ended }
        #expect(reports.map(\.report) == [.loaded(nil), .ended])
    }

    @Test func aSeekToTheEndBeforeTheFirstSoundIsToldToo() async throws {
        command(1, .speak(rate: 1, plays: true))
        command(2, .seek(seconds: 5, plays: true))
        core.state.withLock { ($0.start, $0.made, $0.isOver) = (5, 5, true) }
        let end = try await wait(1) { $0 == .ended }
        #expect(reports.map(\.report) == [.loaded(nil), .sought, .ended])
        command(3, .seek(seconds: 4, plays: true))
        try await waitForTime(after: end) { $0 > 4.1 }
    }

    @Test func aSeekIsDoneAtOnce() async throws {
        made(60)
        command(1, .speak(rate: 1, plays: true))
        try await waitForTime { $0 > 0.2 }
        let told = reports.count
        command(2, .seek(seconds: 30, plays: true))
        #expect(reports[told].number == 2 && reports[told].report == .sought)
        try await waitForTime(after: told) { $0 > 30.2 }
        command(3, .seek(seconds: 10, plays: false))
        let paused = reports.count
        try await Task.sleep(for: .milliseconds(200))
        #expect(reports.count == paused)
        command(4, .start)
        try await waitForTime(after: paused) { $0 > 10.1 && $0 < 11 }
        #expect(!times.contains { $0 > 11 && $0 < 30 })
    }

    @Test func aSeekBeforeTheFirstSoundIsToldAfterIt() async throws {
        command(1, .speak(rate: 1, plays: true))
        command(2, .seek(seconds: 5, plays: true))
        // The core has moved the user already.
        core.state.withLock { ($0.start, $0.made) = (5, 20) }
        try await waitForTime { $0 > 5.1 }
        #expect(reports.prefix(2).map(\.number) == [1, 2])
        #expect(times.allSatisfy { $0 >= 5 })
    }

    @Test func theRateHolds() async throws {
        made(60)
        command(1, .speak(rate: 2, plays: true))
        try await waitForTime { $0 > 0.4 }
        let (start, clock) = (times.last!, ContinuousClock.now)
        try await Task.sleep(for: .milliseconds(1_000))
        let rate = (times.last! - start) / ((ContinuousClock.now - clock) / .seconds(1))
        #expect(abs(rate - 2) < 0.3)
        command(2, .setRate(1))
        try await Task.sleep(for: .milliseconds(200))
        let (later, then) = (times.last!, ContinuousClock.now)
        try await Task.sleep(for: .milliseconds(1_000))
        #expect(abs((times.last! - later) / ((ContinuousClock.now - then) / .seconds(1)) - 1) < 0.2)
    }

    @Test func oneThatWasReplacedSaysNothing() async throws {
        made(20)
        command(1, .speak(rate: 1, plays: true))
        try await waitForTime { $0 > 0.1 }
        let told = reports.count
        command(2, .speak(rate: 1, plays: true))
        try await waitForTime(2) { $0 > 0.2 }
        #expect(!reports[told...].contains { $0.number == 1 })
        command(3, .unload)
        let last = reports.count
        try await Task.sleep(for: .milliseconds(200))
        #expect(reports.count == last)
    }

    @Test func speechIsMadeAwayFromTheMainThread() async throws {
        command(4, .make)
        try await wait(4) { $0 == .made }
        core.state.withLock { $0.makeFails = true }
        command(5, .make)
        try await wait(5) { $0 == .makeFailed }
        core.state.withLock {
            #expect($0.makes == [4, 5])
            #expect(!$0.wasOnMain)
        }
    }

    @Test func theModelIsFreedOnceNobodyWantsIt() async throws {
        core.state.withLock { $0.refusals = 2 }
        let maker = SpeechMaker(core, idle: .milliseconds(100))
        for number in 1...4 as ClosedRange<UInt64> {
            maker.make(number) { _, _ in }
            try await Task.sleep(for: .milliseconds(40))
        }
        #expect(core.state.withLock(\.unloads) == 0, "it is in use")
        try await Task.sleep(for: .milliseconds(800))
        #expect(core.state.withLock(\.unloads) == 3)
    }

    /// The second is asked for before the app hears that the first is done, and takes longer than the model is kept.
    @Test func theModelIsKeptAfterTheLastUse() async throws {
        core.state.withLock { $0.makeTakes = [0, 0.7] }
        let maker = SpeechMaker(core, idle: .milliseconds(400))
        for number in 1...2 as ClosedRange<UInt64> { maker.make(number) { _, _ in } }
        try await Task.sleep(for: .milliseconds(950))
        #expect(core.state.withLock(\.unloads) == 0, "it was just used")
        try await Task.sleep(for: .milliseconds(600))
        #expect(core.state.withLock(\.unloads) == 1)
    }
}
