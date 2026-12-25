import AVFoundation
import BookImport
import Foundation
import SwiftData
import Testing

@testable import Koro
@testable import KoroLibrary

/// A restore changes many records and saves once. The player saves the same context and plays files the restore replaces.
@MainActor
@Suite(.serialized) struct RestoreWhilePlayingTests {
    private struct Failure: Error {}

    @Test func aRestoreThatFailsWhileItsEntryPlaysLeavesTheLibraryAndItsFilesAsTheyWere() async throws {
        let device = try Device()
        defer { device.cleanUp() }
        let entry = device.entry
        let old = try #require(entry.audioFileURL)
        let bytes = try Data(contentsOf: old)
        let hash = entry.audioHash
        let archive = try await device.newerBackup()
        let filesBefore = try device.libraryFiles()

        // The player has moved, and has not saved where it is yet.
        device.session.play(entry.id, at: 2)
        let item = try #require(device.session.currentItem)
        #expect(entry.lastPosition == nil)
        let announced = Announcements(of: entry.id)

        var saves = 0
        await #expect(throws: Failure.self) {
            try await BackupManager.shared.restoreBackup(
                from: archive, modelContext: device.context,
                save: { context in
                    saves += 1
                    if saves > 1 { throw Failure() }
                    try context.save()
                })
        }

        // What is stored, not only what the context shows.
        let stored = ModelContext(device.container)
        #expect(try stored.fetch(FetchDescriptor<Folder>()).isEmpty)
        let kept = try #require(try stored.fetch(FetchDescriptor<Entry>()).first)
        #expect(kept.title == "Mine" && kept.audioHash == hash)
        #expect(kept.audioFileURL?.lastPathComponent == old.lastPathComponent)
        #expect(!device.context.hasChanges)
        #expect(entry.title == "Mine" && entry.audioHash == hash)
        #expect(try Data(contentsOf: old) == bytes)

        // The player is where it was, and its place is saved.
        #expect(announced.kinds.isEmpty)
        #expect(device.session.entryID == entry.id && device.session.playWhenReady)
        #expect(device.session.currentItem === item)
        #expect(abs((kept.lastPosition ?? 0) - 2) < 0.1)

        // The files the restore brought in go in the background.
        let deadline = ContinuousClock.now + .seconds(10)
        var files = try device.libraryFiles()
        while files != filesBefore, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(50))
            files = try device.libraryFiles()
        }
        #expect(files == filesBefore)
    }

    @Test func theReplacedAudioOfThePlayingEntryIsAnnouncedOnceItIsStored() async throws {
        let device = try Device()
        defer { device.cleanUp() }
        let entry = device.entry
        let archive = try await device.newerBackup()
        device.session.play(entry.id, at: 2)

        var savedWhenAnnounced: [Bool] = []
        let id = entry.id
        let context = device.context
        let token = NotificationCenter.default.addObserver(for: AudioLibrary.Change.self) { change in
            if change.entryID == id { savedWhenAnnounced.append(!context.hasChanges) }
        }
        defer { NotificationCenter.default.removeObserver(token) }
        try await BackupManager.shared.restoreBackup(from: archive, modelContext: context)

        #expect(savedWhenAnnounced == [true])
        #expect(entry.title == "Backup")
        #expect(device.session.entryID == id)
        let playing = (device.session.currentItem?.asset as? AVURLAsset)?.url.lastPathComponent
        #expect(playing != nil && playing == entry.audioFileURL?.lastPathComponent)
    }

    /// The save tells the player of the new position before it hears of the audio.
    @Test func audioStoredForAPausedChapterStartsAtTheWordChosenWhileItWaited() throws {
        let library = try BookLibrary(chapters: [.silent])
        defer { library.cleanUp() }
        let session = library.session
        let entry = library.entries[0]
        entry.recordReadingPlace(offset: 6, at: .now.addingTimeInterval(-60))
        try library.context.save()
        session.play(entry.id, fromTextOffset: 17, tappedWord: true)
        session.pause()
        #expect(session.state == .waiting)

        let staged = try TestAudio.silence()
        try LibraryTransaction.run(in: library.context, changingAudioOf: [entry.id]) {
            try AudioLibrary.install(
                staged, as: library.newFile(), in: entry, tokens: entry.evenTimings(),
                timingsIdentity: entry.textIdentity, hash: "new", within: $0, update: { _ in })
        }

        // "delta", the last of four words in a second.
        #expect(abs(session.currentTime - 0.75) < 0.01)
        #expect(!session.playWhenReady)
    }

    /// The new text has words before the chosen one, so its old offset is another word there.
    /// - Parameter spoken: the chapter is spoken meanwhile, instead of waiting for a file.
    @Test(arguments: [false, true])
    func aWordChosenInTheOldTextIsFoundInTheTextStoredWithTheAudio(spoken: Bool) throws {
        let library = try BookLibrary(chapters: [.silent], speech: spoken)
        let session = library.session
        defer {
            session.shutDown()
            library.cleanUp()
        }
        let entry = library.entries[0]
        session.play(entry.id, fromTextOffset: 11, tappedWord: true)
        session.pause()
        #expect((session.liveSpeech != nil) == spoken)

        let body = "**Нове** 👋🏽 слово, alpha beta gamma delta"
        let text = MarkdownProjection.make(body: body)
        let words = TestAudio.evenWords(of: text.text, duration: 1)
        let gamma = try #require(words.first { $0.word == "gamma" })
        let staged = try TestAudio.silence()
        try LibraryTransaction.run(in: library.context, changingAudioOf: [entry.id]) {
            try AudioLibrary.install(
                staged, as: library.newFile(), in: entry, tokens: try JSONEncoder().encode(words),
                timingsIdentity: text.identity, text: AudioLibrary.TimedText(text), hash: "new", within: $0,
                update: { $0.replaceBody(body) })
        }

        #expect(session.liveSpeech == nil && !session.playWhenReady)
        #expect(abs(session.currentTime - gamma.startTime) < 0.01)
    }

    /// The place in the text outlives the audio, and the save must not show the old player at the start without its words.
    @Test func removingTheAudioOfAPausedChapterDoesNotMoveTheText() throws {
        let library = try BookLibrary(chapters: [.audio])
        defer { library.cleanUp() }
        let session = library.session
        let entry = library.entries[0]
        session.play(entry.id)
        session.pause()
        session.seek(to: 0.8)
        let move = session.pausedMove
        let place = library.folder.readingPlace?.offset
        #expect(place == 17)

        try LibraryTransaction.run(in: library.context, changingAudioOf: [entry.id]) {
            AudioLibrary.removeAudio(from: entry, within: $0)
        }

        #expect(session.pausedMove == move)
        #expect(session.entryID == entry.id && !session.playWhenReady && session.currentItem == nil)
        #expect(entry.readingPlace == place && library.folder.readingPlace?.offset == place)
    }

    /// A newer place of the book that comes in the same change is taken once the player has the new audio.
    @Test func aBookPlaceStoredWithNewAudioIsTakenByThePausedPlayer() throws {
        let library = try BookLibrary(chapters: [.audio, .audio])
        defer { library.cleanUp() }
        let session = library.session
        let (held, other) = (library.entries[0], library.entries[1])
        session.play(held.id)
        session.pause()

        let staged = try TestAudio.silence()
        try LibraryTransaction.run(in: library.context, changingAudioOf: [held.id]) {
            try AudioLibrary.install(
                staged, as: library.newFile(), in: held, tokens: held.evenTimings(),
                timingsIdentity: held.textIdentity, hash: "new", within: $0, update: { _ in })
            library.folder.setReadingPlace(chapter: other, offset: 11, now: .now.addingTimeInterval(60))
        }

        #expect(session.entryID == other.id && !session.playWhenReady)
        #expect(abs(session.currentTime - 0.5) < 0.01)
    }

    // MARK: - Support

    private final class Announcements {
        private(set) var kinds: [AudioLibrary.Change.Kind] = []
        private var token: NotificationCenter.ObservationToken?

        init(of id: UUID) {
            token = NotificationCenter.default.addObserver(for: AudioLibrary.Change.self) { [weak self] change in
                if change.entryID == id { self?.kinds.append(change.kind) }
            }
        }

        isolated deinit { if let token { NotificationCenter.default.removeObserver(token) } }
    }

    /// A library with one entry, "Mine", with five seconds of audio, and a player.
    private final class Device {
        let container: ModelContainer
        let context: ModelContext
        let session: PlaybackSession
        let entry: Entry
        private var archives: [URL] = []

        init() throws {
            container = try Self.makeContainer()
            context = ModelContext(container)
            session = PlaybackSession(
                context: context, publishesNowPlaying: false,
                defaults: UserDefaults(suiteName: "koro-tests-\(UUID().uuidString)")!)
            session.rate = 0.001
            entry = Entry(title: "Mine", body: "alpha beta", updatedAt: .now.addingTimeInterval(-3600))
            try Self.addAudio(to: entry, seconds: 5)
            context.insert(entry)
            try context.save()
        }

        /// A backup of another library: a folder, which is merged first, and a newer copy of the entry with other audio.
        func newerBackup() async throws -> URL {
            let source = ModelContext(try Self.makeContainer())
            let folder = Folder(name: "From the backup")
            source.insert(folder)
            let copy = Entry(id: entry.id, title: "Backup", body: "alpha beta", folder: folder)
            try Self.addAudio(to: copy, seconds: 6)
            defer { copy.audioFileURL.map { try? FileManager.default.removeItem(at: $0) } }
            source.insert(copy)
            try source.save()
            let archive = try await BackupManager.shared.createBackup(modelContext: source)
            archives.append(archive)
            return archive
        }

        /// The audio files in the library's folder that are of this suite: only it uses their extension.
        func libraryFiles() throws -> Set<String> {
            let files = try FileManager.default.contentsOfDirectory(
                at: LibraryFiles.current.documents, includingPropertiesForKeys: nil)
            return Set(files.filter { $0.pathExtension == Self.fileExtension }.map(\.lastPathComponent))
        }

        func cleanUp() {
            session.shutDown()
            let files = archives + [entry.audioFileURL].compactMap { $0 }
            files.forEach { try? FileManager.default.removeItem(at: $0) }
        }

        private static let fileExtension = "wav"

        private static func makeContainer() throws -> ModelContainer {
            try ModelContainer(
                for: Schema(LibrarySchema.models), configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        }

        private static func addAudio(to entry: Entry, seconds: Int) throws {
            let file = LibraryFiles.current.documents.appending(path: "\(UUID().uuidString).\(fileExtension)")
            let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 8000, channels: 1))
            let frames = AVAudioFrameCount(8000 * seconds)
            let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames))
            buffer.frameLength = frames
            try AVAudioFile(forWriting: file, settings: format.settings).write(from: buffer)
            entry.audioFileName = file.lastPathComponent
            try entry.timeAudio(duration: TimeInterval(seconds), hash: FileHashing.sha256(url: file))
            // A recording would not give way to the backup's audio.
            entry.audioOrigin = SpeechInput.origin(
                textIdentity: entry.textIdentity, voice: "af_heart", speed: 1, modelVersion: "r")
        }
    }
}
