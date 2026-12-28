import AVFoundation
import KoroBindings
import Testing

@testable import Koro

/// The player of the system does what the machine of the core takes for granted. Nothing is heard.
@MainActor @Suite(.serialized, .timeLimit(.minutes(1))) final class FileSoundTests {
    let sound = FileSound(isMuted: true)
    let folder = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
    private var reports: [(number: UInt64, report: SoundReport)] = []

    init() throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        sound.report = { [weak self] in self?.reports.append(($0, $1)) }
    }

    deinit { try? FileManager.default.removeItem(at: folder) }

    /// Silence that takes so long.
    private func file(_ seconds: Double) throws -> String {
        let url = folder.appending(path: "\(UUID().uuidString).wav")
        let format = AVAudioFormat(standardFormatWithSampleRate: 8000, channels: 1)!
        let file = try AVAudioFile(forWriting: url, settings: format.settings)
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(seconds * 8000))!
        buffer.frameLength = buffer.frameCapacity
        try file.write(from: buffer)
        return url.path
    }

    private func command(_ number: UInt64, _ action: PlayerAction) { sound.carryOut(PlayerCommand(number: number, action: action)) }

    private func load(_ number: UInt64, _ file: String, from start: Double = 0, plays: Bool = true, prepared: UInt64? = nil) {
        command(number, .load(file: file, start: start, rate: 1, plays: plays, prepared: prepared))
    }

    /// Waits for a report, and gives its place among all.
    @discardableResult
    private func wait(_ number: UInt64, _ matches: (SoundReport) -> Bool) async throws -> Int {
        for _ in 0..<500 {
            if let index = reports.firstIndex(where: { $0.number == number && matches($0.report) }) { return index }
            try await Task.sleep(for: .milliseconds(10))
        }
        Issue.record("\(number) was not told: \(reports)")
        throw CancellationError()
    }

    private func isLoaded(_ report: SoundReport) -> Bool { if case .loaded = report { true } else { false } }

    private var times: [Double] { reports.compactMap { if case .time(let seconds) = $0.report { seconds } else { nil } } }

    @Test func itStartsWhereItShouldAndTellsNoTimeFromBefore() async throws {
        load(1, try file(5), from: 2)
        let loaded = try await wait(1, isLoaded)
        guard case .loaded(let duration?) = reports[loaded].report else { return #expect(Bool(false)) }
        #expect(abs(duration - 5) < 0.01)
        try await wait(1) { if case .time(let seconds) = $0 { seconds > 2.3 } else { false } }
        #expect(loaded == 0)
        #expect(times.allSatisfy { $0 >= 1.99 })
    }

    @Test func speechEndsTheFileBeforeIt() async throws {
        load(1, try file(5))
        try await wait(1) { if case .time(let seconds) = $0 { seconds > 0.1 } else { false } }
        command(2, .speak(rate: 1, plays: true))
        command(3, .make)
        // Until the app can speak.
        try await wait(2) { $0 == .failed }
        let count = times.count
        try await Task.sleep(for: .milliseconds(300))
        #expect(times.count == count)
    }

    @Test func pausedItStands() async throws {
        load(1, try file(5), from: 2, plays: false)
        try await wait(1, isLoaded)
        try await Task.sleep(for: .milliseconds(200))
        #expect(times.allSatisfy { abs($0 - 2) < 0.01 })
        command(2, .start)
        try await wait(1) { if case .time(let seconds) = $0 { seconds > 2.2 } else { false } }
        command(3, .stop)
        try await Task.sleep(for: .milliseconds(100))
        let last = times.last
        try await Task.sleep(for: .milliseconds(200))
        #expect(times.last == last)
    }

    @Test func aSeekBeforeItIsLoadedIsWhereItStarts() async throws {
        load(1, try file(5), from: 1)
        command(2, .seek(seconds: 3, plays: true))
        command(3, .seek(seconds: 4, plays: true))
        try await wait(3) { $0 == .sought }
        try await wait(1) { if case .time(let seconds) = $0 { seconds > 4.1 } else { false } }
        #expect(times.allSatisfy { $0 >= 3.99 })
        #expect(!reports.contains { $0.number == 2 })
    }

    /// Back to the beginning, while it still goes to where it should have started.
    @Test func aSeekToTheBeginningReplacesTheStart() async throws {
        let file = try file(5)
        // The start is sought once the file is read, some milliseconds after the load. The seek comes at each of them.
        for delay in stride(from: 0, through: 60, by: 4) {
            reports = []
            let number = UInt64(delay * 10 + 1)
            load(number, file, from: 3, plays: false)
            try await Task.sleep(for: .milliseconds(delay))
            command(number + 1, .seek(seconds: 0, plays: false))
            try await wait(number + 1) { $0 == .sought }
            command(number + 2, .start)
            try await wait(number) { if case .time(let seconds) = $0 { seconds > 0.05 && seconds < 5 } else { false } }
            #expect((times.last ?? 9) < 1, "after \(delay) ms")
        }
    }

    @Test func itPlaysAgainAfterItsEnd() async throws {
        load(1, try file(1), from: 0.7)
        let end = try await wait(1) { $0 == .ended }
        command(2, .seek(seconds: 0.2, plays: true))
        let sought = try await wait(2) { $0 == .sought }
        #expect(sought > end)
        // It takes a third of a second to sound again.
        try await wait(1) { if case .time(let seconds) = $0 { seconds > 0.3 && seconds < 0.6 } else { false } }
        #expect(times.last! < 0.6)
        #expect(reports.filter { $0.report == .ended }.count == 1)
    }

    /// Which comes first is up to the system; the end has to come.
    @Test func aSeekToTheEndEndsIt() async throws {
        load(1, try file(3))
        try await wait(1) { if case .time(let seconds) = $0 { seconds > 0.1 } else { false } }
        command(2, .seek(seconds: 3, plays: true))
        try await wait(2) { $0 == .sought }
        try await wait(1) { $0 == .ended }
    }

    @Test func thePreparedFileIsTakenOver() async throws {
        load(1, try file(5))
        let next = try file(3)
        command(2, .prepare(file: next))
        try await wait(2) { $0 == .prepared }
        load(3, next, prepared: 2)
        let loaded = try await wait(3, isLoaded)
        try await wait(3) { if case .time(let seconds) = $0 { seconds > 0.1 } else { false } }
        // The one before says nothing any more.
        #expect(!reports[loaded...].contains { $0.number == 1 })
    }

    @Test func whatIsNoAudioFails() async throws {
        let file = folder.appending(path: "broken.m4a")
        try Data("no audio".utf8).write(to: file)
        command(1, .prepare(file: file.path))
        try await wait(1) { $0 == .prepareFailed }
        load(2, file.path)
        try await wait(2) { $0 == .failed }
        load(3, folder.appending(path: "missing.m4a").path)
        try await wait(3) { $0 == .failed }
        command(4, .unload)
        #expect(reports.count == 3)
    }

    @Test func theRateHolds() async throws {
        command(1, .load(file: try file(20), start: 0, rate: 2, plays: true, prepared: nil))
        try await wait(1) { if case .time(let seconds) = $0 { seconds > 0.2 } else { false } }
        let (start, clock) = (times.last!, ContinuousClock.now)
        try await Task.sleep(for: .milliseconds(800))
        let seconds = Double((ContinuousClock.now - clock).components.attoseconds) / 1e18
        #expect(abs((times.last! - start) / seconds - 2) < 0.4)
    }
}
