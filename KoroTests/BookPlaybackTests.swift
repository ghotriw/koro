import AVFoundation
import BookImport
import Foundation
import SwiftData
import Testing

@testable import Koro

/// A chapter of a test book.
enum TestChapter {
    /// A primary chapter with a second of audio.
    case audio
    /// A primary chapter whose audio has not arrived.
    case silent
    /// An auxiliary chapter (`linear="no"`) with audio.
    case auxiliary
}

/// A book of chapters with a second of silence each (or none), and a session over it. The session's rate is slow,
/// so the tests send each chapter's end themselves.
@MainActor
final class BookLibrary {
    let context: ModelContext
    let session: PlaybackSession
    let folder: Folder
    private(set) var entries: [Entry] = []
    private var files: [URL] = []
    private let defaults = UserDefaults(suiteName: "koro-book-tests-\(UUID().uuidString)")!

    /// With `speech`, the book has a voice and the session a queue that makes a second of silence per chapter,
    /// held until `fake.releaseAll()` or `fake.release(id)`.
    let queue: AudioQueue?
    let fake = AudioQueueTests.Fake()

    init(chapters: [TestChapter], kind: FolderKind = .book, speech: Bool = false) throws {
        context = try bookContext()
        if speech {
            let work = SpeechWork()
            work.modelAvailable = { _ in true }
            work.availableSpace = { Int64.max }
            let fake = fake
            queue = AudioQueue(
                work: work,
                hooks: AudioQueue.Hooks(
                    makeSpeech: { entry, settings, _ in
                        fake.started.append(entry.id)
                        let id = entry.id
                        if !fake.open, !fake.released.contains(id) { fake.holding.insert(id) }
                        let identity = entry.textIdentity
                        while fake.holding.contains(id) {
                            try Task.checkCancellation()
                            try await Task.sleep(for: .milliseconds(5))
                        }
                        let directory = URL.temporaryDirectory.appending(
                            path: UUID().uuidString, directoryHint: .isDirectory)
                        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                        let file = directory.appending(path: "speech.caf")
                        try FileManager.default.moveItem(at: try BookLibrary.silence(), to: file)
                        return TTSService.StagedSpeech(
                            entryID: id, directory: directory, audioURL: file, tokens: Data(),
                            audioHash: UUID().uuidString, textIdentity: identity, voice: settings.voice,
                            speed: settings.speed, modelVersion: "r")
                    },
                    installSpeech: { staged, entry in
                        let words = BookLibrary.evenWords(of: entry.projection.text, duration: 1)
                        let destination = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
                            .appending(path: "\(UUID().uuidString).caf")
                        try AudioLibrary.install(
                            staged.audioURL, as: destination, in: entry, tokens: try JSONEncoder().encode(words),
                            timingsIdentity: staged.textIdentity, hash: staged.audioHash,
                            update: { $0.audioOrigin = staged.origin }, commit: { try entry.modelContext?.save() })
                        staged.discard()
                    },
                    align: { run in
                        try await fake.onAlign?(run)
                        fake.aligned.append(run.entry.id)
                    },
                    modelVersion: { _ in "r" }))
            queue?.configure(context: context)
        } else {
            queue = nil
        }
        session = PlaybackSession(
            context: context, publishesNowPlaying: false, defaults: defaults, queue: queue)
        session.synthesize = { text, _, _, stream in
            let frames = 10 * SpeechBuffer.hz
            stream.audio(Array(repeating: 0, count: frames))
            stream.completed(
                .init(
                    source: 0..<text.utf16.count, frames: 0..<frames,
                    words: BookLibrary.evenWords(of: text, duration: 10)))
            return text.utf16.count
        }
        session.rate = 0.01
        folder = Folder(name: "Book")
        folder.kind = kind
        if speech { folder.setSpeechSettings(voice: "af_heart", speed: 1, now: Date(timeIntervalSince1970: 1_000)) }
        context.insert(folder)
        for (index, chapter) in chapters.enumerated() {
            let entry = Entry(
                title: "Chapter \(index)", body: "alpha beta gamma delta", sortOrder: index, folder: folder)
            entry.isPrimary = chapter != .auxiliary
            if chapter != .silent {
                let file = newFile()
                try FileManager.default.moveItem(at: try Self.silence(), to: file)
                entry.audioFileURL = file
            }
            context.insert(entry)
            entries.append(entry)
        }
        try context.save()
    }

    func cleanUp() { files.forEach { try? FileManager.default.removeItem(at: $0) } }

    func newFile() -> URL {
        let url = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appending(path: "\(UUID().uuidString).caf")
        files.append(url)
        return url
    }

    /// Installs a second of silence into the entry the way generation and sync do.
    func installAudio(in entry: Entry) throws {
        let destination = newFile()
        try AudioLibrary.install(
            try Self.silence(), as: destination, in: entry, tokens: nil, hash: UUID().uuidString, update: { _ in },
            commit: { try context.save() })
    }

    /// One word timing per word of `text`, each sharing `duration` equally.
    static func evenWords(of text: String, duration: TimeInterval) -> [WordToken] {
        let ns = text as NSString
        var ranges: [NSRange] = []
        ns.enumerateSubstrings(in: NSRange(location: 0, length: ns.length), options: .byWords) { _, range, _, _ in
            ranges.append(range)
        }
        let share = duration / Double(max(ranges.count, 1))
        return ranges.enumerated().map { index, range in
            WordToken(
                word: ns.substring(with: range), nsRange: range, startTime: Double(index) * share,
                endTime: Double(index + 1) * share)
        }
    }

    static func silence(seconds: Int = 1) throws -> URL {
        let url = URL.temporaryDirectory.appending(path: "\(UUID().uuidString).caf")
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 8000, channels: 1))
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(8000 * seconds)))
        buffer.frameLength = AVAudioFrameCount(8000 * seconds)
        try AVAudioFile(forWriting: url, settings: format.settings).write(from: buffer)
        return url
    }

    /// Sends the loaded item's end and waits until the session has moved on from it.
    func endCurrentItem() async throws {
        let item = try #require(session.currentItem)
        NotificationCenter.default.post(name: AVPlayerItem.didPlayToEndTimeNotification, object: item)
        try await wait { self.session.currentItem !== item }
    }

    /// Polls until `condition` holds; fails the test when it does not within `timeout`.
    func wait(
        timeout: Duration = .seconds(30), sourceLocation: SourceLocation = #_sourceLocation,
        until condition: () -> Bool
    ) async throws {
        let deadline = ContinuousClock.now + timeout
        while !condition() {
            guard ContinuousClock.now < deadline else {
                Issue.record("Timed out waiting for a condition", sourceLocation: sourceLocation)
                return
            }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    func settle() async throws {
        try await wait { self.session.state != .preparing && self.session.duration != nil }
    }
}

@MainActor
@Suite struct BookPlaybackTests {
    @Test func continuousPlaybackSkipsAnAuxiliaryChapterInABook() async throws {
        let library = try BookLibrary(chapters: [.audio, .auxiliary, .audio])
        defer { library.cleanUp() }
        let session = library.session
        session.play(library.entries[0].id)

        try await library.endCurrentItem()

        #expect(session.entryID == library.entries[2].id)
        #expect(session.playWhenReady)
    }

    @Test func aChapterWithoutAudioIsWaitedForNotSkipped() async throws {
        let library = try BookLibrary(chapters: [.audio, .silent, .audio])
        defer { library.cleanUp() }
        let session = library.session
        session.play(library.entries[0].id)

        try await library.endCurrentItem()

        #expect(session.state == .waiting)
        #expect(session.entryID == library.entries[1].id)
        #expect(session.playWhenReady)
        #expect(session.hasMiniPlayer)
        #expect(library.folder.readingPlace?.entryID == library.entries[1].id)
        #expect(library.folder.readingPlace?.offset == 0)
        #expect(library.folder.lastEntryID == nil)
    }

    @Test func audioInstalledForTheAwaitedChapterStartsItWhileTheWishToPlayHolds() async throws {
        let library = try BookLibrary(chapters: [.audio, .silent])
        defer { library.cleanUp() }
        let session = library.session
        session.play(library.entries[0].id)
        try await library.endCurrentItem()
        #expect(session.state == .waiting)

        try library.installAudio(in: library.entries[1])
        try await library.settle()

        #expect(session.state == .ready)
        #expect(session.entryID == library.entries[1].id)
        #expect(session.playWhenReady)
    }

    @Test func pausingWhileWaitingLoadsTheArrivingAudioPaused() async throws {
        let library = try BookLibrary(chapters: [.audio, .silent])
        defer { library.cleanUp() }
        let session = library.session
        session.play(library.entries[0].id)
        try await library.endCurrentItem()

        session.pause()
        #expect(session.state == .waiting)
        #expect(!session.playWhenReady)

        try library.installAudio(in: library.entries[1])
        try await library.settle()

        #expect(session.state == .ready)
        #expect(!session.playWhenReady)
    }

    @Test func playingWhileWaitingWishesForTheAudioToStartWhenItArrives() async throws {
        let library = try BookLibrary(chapters: [.audio, .silent])
        defer { library.cleanUp() }
        let session = library.session
        session.play(library.entries[0].id)
        try await library.endCurrentItem()
        session.pause()

        session.play()
        #expect(session.state == .waiting)
        #expect(session.playWhenReady)

        try library.installAudio(in: library.entries[1])
        try await library.settle()

        #expect(session.playWhenReady)
    }

    @Test func deletingTheAwaitedChapterEmptiesTheSession() async throws {
        let library = try BookLibrary(chapters: [.audio, .silent])
        defer { library.cleanUp() }
        let session = library.session
        session.play(library.entries[0].id)
        try await library.endCurrentItem()

        DeletionService.delete(library.entries[1], in: library.context)
        try library.context.save()

        #expect(session.state == .idle)
        #expect(session.entryID == nil)
    }

    @Test func nextAndPreviousMoveFromAWaitingChapterByTheBookPolicy() async throws {
        let library = try BookLibrary(chapters: [.audio, .silent, .auxiliary, .audio])
        defer { library.cleanUp() }
        let session = library.session
        session.play(library.entries[0].id)
        try await library.endCurrentItem()
        #expect(session.entryID == library.entries[1].id)

        // The auxiliary chapter is skipped.
        session.next()
        #expect(session.entryID == library.entries[3].id)
        #expect(session.playWhenReady)

        session.previous()
        #expect(session.entryID == library.entries[1].id)
        #expect(session.state == .waiting)
        #expect(session.playWhenReady)

        session.previous()
        #expect(session.entryID == library.entries[0].id)
    }

    @Test func aChapterWithoutAudioChosenByHandInABookWaits() throws {
        let library = try BookLibrary(chapters: [.audio, .silent])
        defer { library.cleanUp() }
        let session = library.session

        session.play(library.entries[1].id)

        #expect(session.state == .waiting)
        #expect(session.playWhenReady)
        #expect(library.folder.readingPlace?.entryID == library.entries[1].id)
    }

    @Test func aCollectionStillSkipsEntriesWithoutAudioAndAuxiliaryOnesPlay() async throws {
        let library = try BookLibrary(chapters: [.audio, .silent, .auxiliary], kind: .collection)
        defer { library.cleanUp() }
        let session = library.session
        session.play(library.entries[0].id)

        try await library.endCurrentItem()

        #expect(session.entryID == library.entries[2].id)
        #expect(session.state != .waiting)
    }

    @Test func aBookEndsAfterItsLastPrimaryChapter() async throws {
        let library = try BookLibrary(chapters: [.audio, .auxiliary])
        defer { library.cleanUp() }
        let session = library.session
        session.play(library.entries[0].id)

        let item = try #require(session.currentItem)
        NotificationCenter.default.post(name: AVPlayerItem.didPlayToEndTimeNotification, object: item)
        try await library.wait { session.state == .finished }

        #expect(session.state == .finished)
    }
}

@MainActor
@Suite struct BookPlaybackRulesTests {
    @Test func aWaitingSessionLetsTheAudioSessionGoAndTakesItAgainWhenAudioArrives() async throws {
        let library = try BookLibrary(chapters: [.audio, .silent])
        defer { library.cleanUp() }
        let session = library.session
        session.play(library.entries[0].id)
        #expect(session.audioSessionHeld)

        try await library.endCurrentItem()

        #expect(session.state == .waiting)
        #expect(session.playWhenReady)
        #expect(!session.audioSessionHeld)

        try library.installAudio(in: library.entries[1])
        try await library.settle()

        #expect(session.playWhenReady)
        #expect(session.audioSessionHeld)
    }

    @Test func playWhileWaitingTakesAudioThatArrivedMeanwhile() async throws {
        let library = try BookLibrary(chapters: [.audio, .silent])
        defer { library.cleanUp() }
        let session = library.session
        session.play(library.entries[0].id)
        try await library.endCurrentItem()
        session.pause()
        // Audio lands with no notification the session saw: it was holding another chapter, say.
        let file = library.newFile()
        try FileManager.default.moveItem(at: try BookLibrary.silence(), to: file)
        library.entries[1].audioFileURL = file

        session.play()
        try await library.settle()

        #expect(session.state == .ready)
        #expect(session.entryID == library.entries[1].id)
        #expect(session.playWhenReady)
    }

    @Test(arguments: [FolderKind.book, .collection])
    func closingAWaitingSessionEmptiesIt(kind: FolderKind) async throws {
        let library = try BookLibrary(chapters: [.audio, .silent])
        defer { library.cleanUp() }
        let session = library.session
        session.play(library.entries[0].id)
        try await library.endCurrentItem()
        session.pause()

        session.dismiss()

        #expect(session.state == .idle)
        #expect(session.entryID == nil)
        #expect(!session.hasMiniPlayer)
    }

    @Test func readingAFolderWhileAnotherFolderPlaysStillMovesItsResume() throws {
        let library = try BookLibrary(chapters: [.audio, .audio], kind: .collection)
        defer { library.cleanUp() }
        let podcast = Folder(name: "Podcast")
        library.context.insert(podcast)
        let episode = Entry(title: "Episode", body: "body", folder: podcast)
        let file = library.newFile()
        try FileManager.default.moveItem(at: try BookLibrary.silence(), to: file)
        episode.audioFileURL = file
        library.context.insert(episode)
        try library.context.save()
        library.session.play(episode.id)

        library.session.noteReading(library.entries[1])

        #expect(library.folder.lastEntryID == library.entries[1].id)
    }

    @Test func readingWhilePlayingInTheSameFolderLeavesResumeAlone() throws {
        let library = try BookLibrary(chapters: [.audio, .audio], kind: .collection)
        defer { library.cleanUp() }
        library.session.play(library.entries[0].id)

        library.session.noteReading(library.entries[1])

        #expect(library.folder.lastEntryID == library.entries[0].id)
    }

    @Test func aNewFolderPlaysOnByDefault() async throws {
        let library = try BookLibrary(chapters: [.audio, .audio], kind: .collection)
        defer { library.cleanUp() }
        #expect(library.folder.continuousPlayback)
        library.session.play(library.entries[0].id)

        try await library.endCurrentItem()

        #expect(library.session.entryID == library.entries[1].id)
    }

    @Test func aFolderTurnedOffStopsAtTheEndOfTheEntry() async throws {
        let library = try BookLibrary(chapters: [.audio, .audio], kind: .collection)
        defer { library.cleanUp() }
        library.folder.setContinuousPlayback(false)
        library.session.play(library.entries[0].id)
        let item = try #require(library.session.currentItem)
        NotificationCenter.default.post(name: AVPlayerItem.didPlayToEndTimeNotification, object: item)
        try await library.wait { library.session.state == .finished }

        #expect(library.session.entryID == library.entries[0].id)
    }

    @Test func theChoiceInThePropertiesWritesOnlyWhenItDiffersFromOn() {
        let folder = Folder(name: "F")

        #expect(!folder.applyContinuousPlaybackChoice(true))
        #expect(folder.continuousPlaybackUpdatedAt == nil)
        #expect(folder.applyContinuousPlaybackChoice(false))
        #expect(!folder.continuousPlayback)
    }
}

// MARK: - The test book

#if DEBUG
    @MainActor
    @Suite struct TestBookFixtureTests {
        /// `DebugFixtures/TestBook/` at the repository root, found from this file.
        static let fixture = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "DebugFixtures/TestBook")

        private func importFixture(_ library: ImportedLibrary) async throws -> Folder {
            try await DebugTestBook.importWithAudio(
                from: Self.fixture, into: library.context, storage: library.storage)
        }

        private func removeAudio(of folder: Folder) {
            for entry in folder.entries {
                if let url = entry.audioFileURL { try? FileManager.default.removeItem(at: AudioLibrary.file(of: url)) }
            }
        }

        @Test func theFixtureImportsWithFourChaptersAndCurrentTimingsForTheFirstTwoAudioChapters() async throws {
            let library = try ImportedLibrary()
            defer { library.cleanUp() }
            let folder = try await importFixture(library)
            defer { removeAudio(of: folder) }
            let entries = folder.entries.inLibraryOrder()

            #expect(entries.map(\.title) == DebugTestBook.chapters.map(\.title))
            #expect(entries.map(\.isPrimary) == [true, false, true, true])
            #expect(entries.map { $0.audioFileURL != nil } == [true, false, true, false])
            for entry in [entries[0], entries[2]] {
                #expect(entry.timingsAreCurrent)
                #expect(!entry.words.isEmpty)
                #expect(entry.audioHash != nil)
            }
            #expect(folder.continuousPlayback)
            #expect(folder.kind == .book)
        }

        @Test func theThirdAudioSetFillsTheChapterWithoutAudioWithCurrentTimings() async throws {
            let library = try ImportedLibrary()
            defer { library.cleanUp() }
            let folder = try await importFixture(library)
            defer { removeAudio(of: folder) }

            try await DebugTestBook.installLastAudio(in: folder, from: Self.fixture)

            let last = try #require(folder.entries.inLibraryOrder().last)
            #expect(last.audioFileURL != nil)
            #expect(last.timingsAreCurrent)
            #expect(!last.words.isEmpty)
        }

        @Test func theFixtureBookPlaysThroughSkipsTheAuxiliaryChapterWaitsAndStartsOnInstall() async throws {
            let library = try ImportedLibrary()
            defer { library.cleanUp() }
            let folder = try await importFixture(library)
            defer { removeAudio(of: folder) }
            let entries = folder.entries.inLibraryOrder()
            let session = PlaybackSession(
                context: library.context, publishesNowPlaying: false,
                defaults: UserDefaults(suiteName: "koro-fixture-\(UUID().uuidString)")!)
            session.rate = 0.01
            let helper = BookLibraryWaiter(session: session)

            session.play(entries[0].id)
            try await helper.endCurrentItem()
            #expect(session.entryID == entries[2].id)

            try await helper.endCurrentItem()
            #expect(session.state == .waiting)
            #expect(session.entryID == entries[3].id)

            try await DebugTestBook.installLastAudio(in: folder, from: Self.fixture)
            try await helper.wait { session.state == .ready && session.duration != nil }

            #expect(session.entryID == entries[3].id)
            #expect(session.playWhenReady)
        }
    }

    /// The waiting helpers of `BookLibrary` for a session built elsewhere.
    @MainActor
    private struct BookLibraryWaiter {
        let session: PlaybackSession

        func endCurrentItem() async throws {
            try await wait { session.currentItem != nil && session.duration != nil }
            let item = try #require(session.currentItem)
            NotificationCenter.default.post(name: AVPlayerItem.didPlayToEndTimeNotification, object: item)
            try await wait { session.currentItem !== item }
        }

        func wait(timeout: Duration = .seconds(30), until condition: () -> Bool) async throws {
            let deadline = ContinuousClock.now + timeout
            while !condition() {
                guard ContinuousClock.now < deadline else {
                    Issue.record("Timed out waiting for a condition")
                    return
                }
                try await Task.sleep(for: .milliseconds(10))
            }
        }
    }
#endif
