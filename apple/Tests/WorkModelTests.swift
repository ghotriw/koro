import AVFoundation
import Foundation
import KoroBindings
import Synchronization
import Testing

@testable import Koro

/// Work that a test hands out. What it does not expect fails.
final class FakeWork: KoroWorkProtocol {
    /// Whether to call again.
    let calls = Calls<any WorkTools, Bool> { _ in false }
    let paused = Mutex<[Bool]>([])

    func work(tools: any WorkTools) throws -> Bool { try calls.call(tools) }
    let unloads = Calls<Void, Bool> { _ in true }
    func unloadModel() -> Bool { try! unloads.call(()) }
    func toDo() throws -> WorkToDo { throw Broken() }
    func setPaused(isPaused: Bool) { paused.withLock { $0.append(isPaused) } }
    func bookAudio(book: String, app: Speech) throws -> BookAudio { throw Broken() }
    func entryAudio(entry: String, app: Speech) throws -> EntryAudio { throw Broken() }
    let cancelled = Calls<[String], Void> { _ in }
    func generate(entries: [String], app: Speech) throws -> UInt32 { throw Broken() }
    func generateAgain(entry: String, speech: Speech, agreed: String?) throws { throw Broken() }
    struct Choice: Equatable { let entry, name, contents: String; let format: RecordingFormat }
    let chosen = Calls<Choice, Void> { _ in }
    func chooseFile(entry: String, file: String, name: String, format: RecordingFormat, free: UInt64?) throws {
        guard free ?? 0 > 0 else { throw Broken() }
        try chosen.call(Choice(entry: entry, name: name, contents: try String(contentsOfFile: file, encoding: .utf8), format: format))
    }
    let listened = Calls<String, Void> { _ in }
    func alignToListen(entry: String) throws { try listened.call(entry) }
    func forgetFile(entry: String) throws { throw Broken() }
    func align(entries: [String], agreed: [String]) throws -> UInt32 { throw Broken() }
    struct Removal: Equatable { let agreed: [AgreedAudio]; let playing: String? }
    let removed = Calls<Removal, UInt32> { _ in 1 }
    func removeAudio(agreed: [AgreedAudio], playing: String?) throws -> UInt32 { try removed.call(Removal(agreed: agreed, playing: playing)) }
    func cancel(entries: [String]) throws { try cancelled.call(entries) }
    func retry(entry: String) throws { throw Broken() }
}

final class FakeAwake: Awake {
    private(set) var isHeld = false
    func hold() { isHeld = true }
    func letGo() { isHeld = false }
}

@MainActor @Suite(.timeLimit(.minutes(1))) struct WorkModelTests {
    let core = FakeWork()
    let awake = FakeAwake()
    let work: WorkModel

    init() { work = WorkModel(core, folder: .temporaryDirectory, awake: awake) }

    @Test func itIsCalledUntilThereIsNothingToDo() async {
        core.calls.hold()
        work.wake()
        for goesOn in [true, true, false] { await core.calls.next().answer(goesOn) }
        await settled()
        #expect(core.calls.asked.count == 3)
    }

    /// The core can have looked before the job came.
    @Test func whatComesMeanwhileIsAskedForAfterwards() async {
        core.calls.hold()
        work.wake()
        let first = await core.calls.next()
        work.changed()
        work.wake()
        first.answer(false)
        await core.calls.next().answer(false)
        await settled()
        #expect(core.calls.asked.count == 2)
        #expect(work.revision == 1)
    }

    @Test func aFailureOfTheLibraryIsSaidAndTheNextJobIsTried() async {
        var said: [String] = []
        work.failed = { said.append($0) }
        core.calls.answer { _ in throw Broken() }
        work.wake()
        _ = await wait { said.count == 1 }
        #expect(said == ["Broken"])
        core.calls.answer { _ in false }
        work.wake()
        await wait { core.calls.asked.count == 2 }
        #expect(said.count == 1)
    }

    @Test func theProgressIsShownWhileItWorksAndTheDeviceStaysAwake() async {
        core.calls.hold()
        work.wake()
        let call = await core.calls.next()
        #expect(work.progress == nil && !awake.isHeld)
        call.asked.progress(entry: "a", percent: 40)
        #expect(await appears { work.progress } == WorkModel.Progress(entry: "a", percent: 40))
        #expect(awake.isHeld)
        call.answer(false)
        await wait { work.progress == nil }
        #expect(!awake.isHeld)
    }

    @Test func aPauseIsToldAndWithItsEndTheWorkGoesOn() async {
        work.pause(true)
        #expect(core.calls.asked.isEmpty)
        work.pause(false)
        await wait { core.calls.asked.count == 1 }
        #expect(core.paused.withLock { $0 } == [true, false])
    }

    @Test func theModelGoesAWhileAfterTheWork() async {
        let work = WorkModel(core, folder: .temporaryDirectory, awake: awake, idle: .milliseconds(200))
        core.calls.hold()
        work.wake()
        let first = await core.calls.next()
        try? await Task.sleep(for: .milliseconds(300))
        #expect(core.unloads.asked.isEmpty)
        first.answer(false)
        await wait { core.unloads.asked.count == 1 }
    }

    // MARK: - With the library

    @Test func jobsAndTheEndOfListeningWakeIt() async {
        let (library, player) = (FakeCore(), FakePlayer())
        let model = LibraryModel(library, player: player, work: work, sound: FakeSound())
        // Jobs of an earlier run.
        await wait { core.calls.asked.count == 1 }
        // The place of the user is saved all the time, and is nothing to it.
        library.tell(places: ["a"])
        await wait { model.revision == 1 }
        #expect(core.calls.asked.count == 1)
        // The voice of a book, which its jobs depend on.
        library.tell(folders: ["a"])
        await wait { core.calls.asked.count == 2 }
        #expect(work.revision == 0)
        library.tell(jobs: ["a"])
        await wait { work.revision == 1 && core.calls.asked.count == 3 }

        player.calls.answer { _ in PlayerAnswer(commands: [], shown: nil, stores: false, wantsSpeech: true) }
        model.player.send(.cameToFront)
        await model.player.settle()
        player.calls.answer { _ in PlayerAnswer(commands: [], shown: nil, stores: false, wantsSpeech: false) }
        #expect(core.calls.asked.count == 3)
        model.player.send(.cameToFront)
        model.player.send(.cameToFront)
        await wait { core.calls.asked.count == 4 }
        await model.player.settle()
        #expect(core.calls.asked.count == 4)
    }

    /// Of a voice that was chosen and what is made with it, the voice is first. Nobody has to stay on the screen for it.
    @Test func changesOfJobsAreMadeInTurnWithThoseOfTheLibrary() async throws {
        let library = FakeCore()
        let model = LibraryModel(library, player: FakePlayer(), work: work, sound: FakeSound())
        let window = WindowModel()
        library.finishCalls.hold()
        model.change(in: window) { try $0.setFinished(id: "a", isFinished: true) }
        for number in 0..<20 { model.changeJobs(in: window) { try $0.cancel(entries: ["\(number)"]) } }
        let first = await library.finishCalls.next()
        #expect(core.cancelled.asked.isEmpty)
        first.answer(())
        try await model.inOrder { _ in }
        #expect(core.cancelled.asked == (0..<20).map { ["\($0)"] })
    }

    /// Once for each time the user wants it, whatever else is shown meanwhile. A job that was cancelled stays so.
    @Test func whoPlaysAChosenFileHasItAligned() async throws {
        let player = FakePlayer()
        let model = LibraryModel(FakeCore(), player: player, work: work, sound: FakeSound())
        func shows(_ entry: String, isWanted: Bool, _ state: PlayerState = .waiting(.file), seconds: Double = 0) async throws {
            player.calls.answer { _ in
                var shown = PlayerShown.sample(entry, isWanted: isWanted)
                (shown.state, shown.seconds) = (state, seconds)
                return PlayerAnswer(commands: [], shown: shown, stores: false, wantsSpeech: false)
            }
            model.player.send(.cameToFront)
            await model.player.settle()
            try await model.inOrder { _ in }
        }
        try await shows("a", isWanted: false)
        #expect(core.listened.asked == [])
        try await shows("a", isWanted: true)
        try await shows("a", isWanted: true, seconds: 1)
        #expect(core.listened.asked == ["a"])
        try await shows("b", isWanted: true)
        try await shows("b", isWanted: false)
        try await shows("b", isWanted: true)
        try await shows("c", isWanted: true, .waiting(.model))
        #expect(core.listened.asked == ["a", "b", "b"])
    }

    /// Paused, the entry has no need of its audio.
    @Test func onlyWhatPlaysKeepsItsAudio() async throws {
        let player = FakePlayer()
        let model = LibraryModel(FakeCore(), player: player, work: work, sound: FakeSound())
        let agreed = [AgreedAudio(entry: "a", hash: "1", isRecording: false), AgreedAudio(entry: "b", hash: "2", isRecording: true)]
        for isWanted in [true, false] {
            player.calls.answer { _ in
                PlayerAnswer(commands: [], shown: .sample("a", isWanted: isWanted), stores: false, wantsSpeech: false)
            }
            model.player.send(.cameToFront)
            await model.player.settle()
            model.removeAudio(agreed)
            try await model.inOrder { _ in }
        }
        #expect(core.removed.asked == ["a", nil].map { .init(agreed: agreed, playing: $0) })
    }

    @Test func aRecordingIsChosenAsTheSettingsSay() async throws {
        let model = LibraryModel(FakeCore(), player: FakePlayer(), work: work, sound: FakeSound())
        let file = URL.temporaryDirectory.appending(path: "\(UUID().uuidString) Глава 1.mp3")
        defer { try? FileManager.default.removeItem(at: file) }
        try "sound".write(to: file, atomically: true, encoding: .utf8)
        try await model.chooseRecording(file, for: "a", tempo: 1.25)
        let call = try #require(core.chosen.asked.first)
        #expect((call.entry, call.name, call.contents) == ("a", file.lastPathComponent, "sound"))
        #expect(call.format.tempo == 1.25)

        let name = UUID().uuidString
        let settings = try #require(UserDefaults(suiteName: name))
        defer { settings.removePersistentDomain(forName: name) }
        #expect(RecordingSettings.format(tempo: 1, in: settings) == RecordingFormat(tempo: 1, bitRate: 64_000, isStereo: false))
        settings.set(96, forKey: RecordingSettings.bitRateKey)
        settings.set(true, forKey: RecordingSettings.stereoKey)
        #expect(RecordingSettings.format(tempo: 1, in: settings) == RecordingFormat(tempo: 1, bitRate: 96_000, isStereo: true))
    }

    /// Two windows can choose for the same text. Play waits for the file that is copied.
    @Test func oneFileIsCopiedForATextAtATime() async throws {
        let player = FakePlayer()
        let model = LibraryModel(FakeCore(), player: player, work: work, sound: FakeSound())
        let file = URL.temporaryDirectory.appending(path: "\(UUID().uuidString).mp3")
        defer { try? FileManager.default.removeItem(at: file) }
        try "sound".write(to: file, atomically: true, encoding: .utf8)
        core.chosen.hold()
        async let first: Void = model.chooseRecording(file, for: "a", tempo: 1)
        let copy = await core.chosen.next()
        #expect(work.copying == ["a"])
        await #expect(throws: LibraryError.self) { try await model.chooseRecording(file, for: "a", tempo: 2) }
        player.calls.answer { _ in
            var shown = PlayerShown.sample("a")
            shown.state = .waiting(.file)
            return PlayerAnswer(commands: [], shown: shown, stores: false, wantsSpeech: false)
        }
        model.player.send(.cameToFront)
        await model.player.settle()
        try await model.inOrder { _ in }
        #expect(core.listened.asked == [])
        copy.answer(())
        try await first
        try await model.inOrder { _ in }
        #expect(work.copying == [] && core.listened.asked == ["a"])
        #expect(core.chosen.asked.map(\.format.tempo) == [1])
    }

    private func settled() async { await wait { work.progress == nil && !awake.isHeld } }

    private func wait(_ isTrue: @MainActor () -> Bool) async {
        while !isTrue() { try? await Task.sleep(for: .milliseconds(5)) }
    }
}

/// The words are where they were given. A click tells it to the sample.
@Suite struct SpeechFileTests {
    @Test func everySampleIsHeardAtItsTime() async throws {
        let path = URL.temporaryDirectory.appending(path: "\(UUID().uuidString).m4a")
        defer { try? FileManager.default.removeItem(at: path) }
        let clicks = [2_000, 40_000, 95_000]
        var samples = [Float](repeating: 0, count: 100_000)
        for click in clicks { for at in 0..<40 { samples[click + at] = sin(Float(at) * 0.8) * 0.8 } }

        let tools = SystemTools(folder: .temporaryDirectory) { _, _ in }
        #expect(try #require(tools.freeSpace()) > 0)
        let file = try tools.encoder(file: path.path(percentEncoded: false))
        // As the groups of speech come, one of them empty.
        for part in [0..<31_337, 31_337..<31_337, 31_337..<100_000] {
            try file.append(samples: samples[part].withUnsafeBytes { Data($0) })
        }
        try file.finish()

        let heard = try await decoded(path)
        #expect(heard.count == samples.count)
        for click in clicks {
            // Where the sound of the click fits best.
            func fit(_ shift: Int) -> Float { (0..<40).reduce(0) { $0 + heard[click + shift + $1] * samples[click + $1] } }
            let best = (-1_000...1_000).max { fit($0) < fit($1) }
            #expect(best == 0, "\(click)")
        }
    }

    /// As a disk leaves it that was full at the end.
    @Test func aFileThatIsNotWholeIsNoAudio() throws {
        let path = URL.temporaryDirectory.appending(path: "\(UUID().uuidString).m4a")
        defer { try? FileManager.default.removeItem(at: path) }
        let file = try SpeechFile(path.path(percentEncoded: false))
        try file.append(samples: Data(count: 200_000))
        try file.finish()
        try AACFile.check(path, has: 50_000)
        #expect(throws: (any Error).self) { try AACFile.check(path, has: 50_001) }
        try Data(contentsOf: path).prefix(500).write(to: path)
        #expect(throws: (any Error).self) { try AACFile.check(path, has: 50_000) }
    }

    @Test func aFileThatCannotBeMadeSaysWhy() {
        let tools = SystemTools(folder: .temporaryDirectory) { _, _ in }
        #expect(throws: EncoderError.self) { try tools.encoder(file: "/nowhere/a.m4a") }
    }

    /// As the player of the system hears it.
    private func decoded(_ url: URL) async throws -> [Float] {
        let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        let track = try await asset.loadTracks(withMediaType: .audio)[0]
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderAudioMixOutput(
            audioTracks: [track],
            audioSettings: [
                AVFormatIDKey: kAudioFormatLinearPCM, AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true, AVLinearPCMIsNonInterleaved: false,
                AVLinearPCMIsBigEndianKey: false, AVSampleRateKey: 24_000, AVNumberOfChannelsKey: 1,
            ])
        let provider = reader.outputProvider(for: output)
        try reader.start()
        var data = Data()
        while let sample = try await provider.next() {
            try sample.withUnsafeSampleBuffer { buffer in
                if let block = buffer.dataBuffer { data += try block.dataBytes() }
            }
        }
        return data.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
    }
}
