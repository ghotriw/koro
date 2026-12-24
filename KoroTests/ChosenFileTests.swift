import Foundation
import SwiftData
import Testing

@testable import Koro
@testable import KoroLibrary

/// Phase 4a, step 6 (docs/books-speech.md, decisions 13, 14 and 17): choosing a file for a chapter, copying it,
/// and aligning the chapters that have one.
@MainActor
@Suite struct ChosenFileTests {
    struct Setup {
        let library: BookLibrary
        let queue: AudioQueue
        let directory: URL
        var chapters: [Entry] { library.entries }
        var fake: AudioQueueTests.Fake { library.fake }
    }

    private func setup(chapters count: Int = 2) throws -> Setup {
        let library = try BookLibrary(chapters: Array(repeating: .silent, count: count), speech: true)
        let queue = try #require(library.queue)
        let directory = URL.temporaryDirectory.appending(
            path: "copies-\(UUID().uuidString)", directoryHint: .isDirectory)
        queue.copiesDirectory = directory
        return Setup(library: library, queue: queue, directory: directory)
    }

    private func file(_ name: String = "chapter.mp3", bytes: Int = 100) throws -> URL {
        let directory = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appending(path: name)
        try Data(count: bytes).write(to: url)
        return url
    }

    private func copies(in s: Setup) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: s.directory.path)) ?? []).sorted()
    }

    private func finish(_ s: Setup) {
        s.library.cleanUp()
        try? FileManager.default.removeItem(at: s.directory)
    }

    private func settle(_ condition: @MainActor () -> Bool) async {
        let deadline = ContinuousClock.now + .seconds(30)
        while !condition(), ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(5)) }
    }

    // MARK: Choosing

    @Test func choosingAFileCopiesItRecordsItAndMakesTheSourceAFileWithoutQueueingAnything() async throws {
        let s = try setup()
        defer { finish(s) }
        let source = try file("Глава 1.mp3", bytes: 250)
        let chapter = s.chapters[0]

        let chosen = try await s.queue.chooseFile(for: chapter, from: source)
        #expect(chosen.originalName == "Глава 1.mp3")
        #expect(chosen.fileExtension == "mp3")
        #expect(chosen.entryID == chapter.id)
        #expect(copies(in: s) == ["\(chosen.fileID.uuidString).mp3"])
        #expect(try Data(contentsOf: chosen.copyURL(in: s.directory)).count == 250)
        #expect(FileManager.default.fileExists(atPath: source.path))  // the user's file is untouched
        #expect(chapter.audioSource == .userFile)
        #expect(chapter.audioSourceUpdatedAt != nil)
        #expect(s.queue.chosenFile(for: chapter.id)?.fileID == chosen.fileID)
        #expect(s.queue.jobs().isEmpty)  // "Align" queues, not choosing
    }

    @Test func choosingAnotherFileGivesANewIdAndRemovesTheEarlierCopy() async throws {
        let s = try setup()
        defer { finish(s) }
        let chapter = s.chapters[0]
        let first = try await s.queue.chooseFile(for: chapter, from: try file("a.mp3"))
        let second = try await s.queue.chooseFile(for: chapter, from: try file("b.mp3"))
        #expect(first.fileID != second.fileID)
        #expect(copies(in: s) == ["\(second.fileID.uuidString).mp3"])
        #expect(s.queue.chosenFile(for: chapter.id)?.originalName == "b.mp3")
        #expect(try s.library.context.fetch(FetchDescriptor<ChosenAudioFile>()).count == 1)
    }

    @Test func notEnoughSpaceRefusesTheCopyWithTheAmountNeeded() async throws {
        let s = try setup()
        defer { finish(s) }
        s.queue.work.availableSpace = { 100 }
        let chapter = s.chapters[0]
        let source = try file(bytes: 1_000)
        await #expect(throws: SpeechWork.Failure.notEnoughSpace(needed: 1_500, available: 100)) {
            _ = try await s.queue.chooseFile(for: chapter, from: source)
        }
        #expect(copies(in: s).isEmpty)
        #expect(s.queue.chosenFile(for: chapter.id) == nil)
        #expect(chapter.audioSource == .book)
    }

    @Test func aFileThatCannotBeReadLeavesNothingHalfWritten() async throws {
        let s = try setup()
        defer { finish(s) }
        let chapter = s.chapters[0]
        await #expect(throws: (any Error).self) {
            _ = try await s.queue.chooseFile(
                for: chapter, from: URL.temporaryDirectory.appending(path: "missing.mp3"))
        }
        #expect(copies(in: s).isEmpty)
        #expect(s.queue.chosenFile(for: chapter.id) == nil)
        #expect(chapter.audioSource == .book)
    }

    @Test func aChapterDeletedWhileItsFileIsCopiedLeavesNoCopyAndNoRecord() async throws {
        let s = try setup()
        defer { finish(s) }
        let source = try file(bytes: 1_000)
        let chapter = s.chapters[0]
        let choosing = Task { _ = try await s.queue.chooseFile(for: chapter, from: source) }
        // The task runs until it waits for the copy.
        await Task.yield()
        try DeletionService.delete(chapter, in: s.library.context)
        try s.library.context.save()

        await #expect(throws: AudioQueue.ResultDiscarded.self) { try await choosing.value }
        #expect(copies(in: s).isEmpty)
        #expect(try s.library.context.fetch(FetchDescriptor<ChosenAudioFile>()).isEmpty)
    }

    @Test func theChapterSurvivesThePickerClearingItsFlagBeforeTheResult() throws {
        let chapter = Entry(title: "Chapter", body: "text")
        var choice = ChapterFileChoice()
        choice.begin(for: chapter)
        #expect(choice.isPresented)
        // The system sets the flag to false before it calls the completion.
        choice.isPresented = false
        #expect(choice.finish() === chapter)
        // The result was taken once.
        #expect(choice.finish() == nil)

        choice.begin(for: chapter)
        choice.isPresented = false
        choice.cancel()
        #expect(choice.finish() == nil)
        #expect(!choice.isPresented)
    }

    @Test func choosingAnotherFileRemovesAnAlignmentThatWaitedWithTheEarlierOne() async throws {
        let s = try setup(chapters: 2)
        defer { finish(s) }
        // The first chapter holds the turn, so the second one's alignment waits.
        s.fake.holding = []
        let gate = SpeechWorkTests.Gate()
        s.fake.onAlign = { _ in try await gate.wait() }
        try await s.queue.chooseFile(for: s.chapters[0], from: try file())
        try await s.queue.chooseFile(for: s.chapters[1], from: try file())
        s.queue.queueAlignment(of: s.chapters)
        await settle { s.queue.job(for: s.chapters[0].id)?.state == .running }
        #expect(s.queue.job(for: s.chapters[1].id)?.state == .queued)

        let second = try await s.queue.chooseFile(for: s.chapters[1], from: try file("new.mp3"))
        #expect(s.queue.job(for: s.chapters[1].id) == nil)
        #expect(s.queue.chosenFile(for: s.chapters[1].id)?.fileID == second.fileID)
        gate.release()
        await settle { s.queue.jobs().isEmpty }
    }

    /// It would hide "Align" behind an error about audio the chapter no longer wants.
    @Test func choosingAFileRemovesAFailedGeneration() async throws {
        let s = try setup(chapters: 1)
        defer { finish(s) }
        let chapter = s.chapters[0]
        try insertFailedJob(.create, for: chapter, in: s)
        try await s.queue.chooseFile(for: chapter, from: try file())
        #expect(s.queue.job(for: chapter.id) == nil)
        #expect(!s.library.context.hasChanges)
    }

    /// It would hide "Generate" behind an error about a file the chapter no longer has.
    @Test func goingBackToTheBooksVoiceRemovesAFailedAlignment() async throws {
        let s = try setup(chapters: 1)
        defer { finish(s) }
        let chapter = s.chapters[0]
        try await s.queue.chooseFile(for: chapter, from: try file())
        try insertFailedJob(.align, for: chapter, in: s)
        try s.queue.useBookVoice(for: chapter)
        #expect(s.queue.job(for: chapter.id) == nil)
        #expect(!s.library.context.hasChanges)
    }

    @Test func aFailedJobStaysWhenTheNewSourceCannotBeSaved() async throws {
        struct DiskFull: Error {}
        let s = try setup(chapters: 1)
        defer { finish(s) }
        let chapter = s.chapters[0]
        try await s.queue.chooseFile(for: chapter, from: try file())
        try insertFailedJob(.align, for: chapter, in: s)
        var saves = 0
        #expect(throws: DiskFull.self) {
            try s.queue.useBookVoice(for: chapter) {
                saves += 1
                if saves == 2 { throw DiskFull() }
                try $0.save()
            }
        }
        #expect(s.queue.job(for: chapter.id)?.state == .failed)
        #expect(chapter.audioSource == .userFile && copies(in: s).count == 1)
    }

    private func insertFailedJob(_ intent: AudioJobIntent, for chapter: Entry, in s: Setup) throws {
        let job = AudioJob(
            entry: chapter, intent: intent, priority: .batch, chosenFileID: s.queue.chosenFile(for: chapter.id)?.fileID)
        job.state = .failed
        s.library.context.insert(job)
        try s.library.context.save()
    }

    // MARK: Align

    @Test func alignQueuesOnlyChaptersWithAFileChosenHereAndAFileSource() async throws {
        let s = try setup(chapters: 4)
        defer { finish(s) }
        try await s.queue.chooseFile(for: s.chapters[0], from: try file())
        try await s.queue.chooseFile(for: s.chapters[2], from: try file())
        s.chapters[2].setAudioSource(.book)  // chosen, but the source went back to the book
        s.chapters[3].setAudioSource(.userFile)  // a file source, no file chosen on this device
        s.fake.holding = []
        let result = s.queue.queueAlignment(of: s.chapters)
        #expect(result == .init(queued: 1, alreadyQueued: 0))
        let job = try #require(s.queue.job(for: s.chapters[0].id))
        #expect(job.intent == .align && job.priority == .batch)
        #expect(job.chosenFileID == s.queue.chosenFile(for: s.chapters[0].id)?.fileID)
        #expect(s.queue.jobs().count == 1)
        s.fake.releaseAll()
        await settle { s.queue.jobs().isEmpty }
    }

    @Test func anAlignJobReadsTheCopyAndRemovesTheFileAndItsCopyWhenItSucceeds() async throws {
        let s = try setup(chapters: 1)
        defer { finish(s) }
        let chapter = s.chapters[0]
        let chosen = try await s.queue.chooseFile(for: chapter, from: try file("a.mp3"))
        var read: URL?
        s.fake.onAlign = { run in
            read = run.copy
            try run.validate()
        }
        s.queue.queueAlignment(of: [chapter])
        await settle { s.queue.jobs().isEmpty && s.queue.work.isIdle }
        #expect(read == chosen.copyURL(in: s.directory))
        #expect(s.fake.aligned == [chapter.id])
        #expect(copies(in: s).isEmpty)
        #expect(s.queue.chosenFile(for: chapter.id) == nil)
    }

    @Test func choosingAnotherFileWhileAlignmentRunsKeepsTheOldCopyUntilItEndsAndDiscardsItsResult() async throws {
        let s = try setup(chapters: 1)
        defer { finish(s) }
        let chapter = s.chapters[0]
        let first = try await s.queue.chooseFile(for: chapter, from: try file("a.mp3"))
        let gate = SpeechWorkTests.Gate()
        s.fake.onAlign = { run in
            try await gate.wait()
            try run.validate()  // throws: the file was replaced meanwhile
        }
        s.queue.queueAlignment(of: [chapter])
        await settle { s.queue.job(for: chapter.id)?.state == .running }

        let second = try await s.queue.chooseFile(for: chapter, from: try file("b.mp3"))
        // The running job reads the first copy, so it stays until that run has ended.
        #expect(Set(copies(in: s)).contains("\(first.fileID.uuidString).mp3"))
        gate.release()
        await settle { !copies(in: s).contains("\(first.fileID.uuidString).mp3") }
        #expect(copies(in: s) == ["\(second.fileID.uuidString).mp3"])
        // Nothing was installed from the first file, and the job queued with it is gone.
        #expect(s.fake.aligned.isEmpty)
        await settle { s.queue.jobs().isEmpty }
        #expect(s.queue.chosenFile(for: chapter.id)?.fileID == second.fileID)
        #expect(chapter.audioHash == nil)
    }

    @Test func aFileChosenJustAfterAnAlignmentSucceedsIsKept() async throws {
        let s = try setup(chapters: 1)
        defer { finish(s) }
        let chapter = s.chapters[0]
        let first = try await s.queue.chooseFile(for: chapter, from: try file("a.mp3"))
        let next = try file("b.mp3")
        var second: ChosenAudioFile?
        s.fake.onAlign = { run in
            try run.validate()
            // The audio is installed; the queue has not looked at the result yet.
            second = try await s.queue.chooseFile(for: chapter, from: next)
        }
        s.queue.queueAlignment(of: [chapter])
        await settle { s.queue.jobs().isEmpty && s.queue.work.isIdle }
        #expect(s.fake.aligned == [chapter.id])
        let kept = try #require(second)
        #expect(kept.fileID != first.fileID)
        #expect(s.queue.chosenFile(for: chapter.id)?.fileID == kept.fileID)
        await settle { copies(in: s).count == 1 }
        #expect(copies(in: s) == ["\(kept.fileID.uuidString).mp3"])
    }

    @Test func aFailedAlignmentKeepsTheChosenFile() async throws {
        struct Unreadable: LocalizedError { var errorDescription: String? { "The file cannot be read." } }
        let s = try setup(chapters: 1)
        defer { finish(s) }
        let chapter = s.chapters[0]
        let chosen = try await s.queue.chooseFile(for: chapter, from: try file())
        s.fake.onAlign = { _ in throw Unreadable() }
        s.queue.queueAlignment(of: [chapter])
        await settle { s.queue.job(for: chapter.id)?.state == .failed }
        #expect(s.queue.job(for: chapter.id)?.message == "The file cannot be read.")
        #expect(s.queue.chosenFile(for: chapter.id)?.fileID == chosen.fileID)
        #expect(copies(in: s) == ["\(chosen.fileID.uuidString).mp3"])
    }

    /// A failure of the earlier file must not outlive it, also when the app ends right after the save.
    @Test func theFailedAlignmentOfTheEarlierFileGoesInTheSameSave() async throws {
        struct Unreadable: Error {}
        struct DiskFull: Error {}
        let s = try setup(chapters: 1)
        defer { finish(s) }
        let chapter = s.chapters[0]
        let first = try await s.queue.chooseFile(for: chapter, from: try file("a.mp3"))
        s.fake.onAlign = { _ in throw Unreadable() }
        s.queue.queueAlignment(of: [chapter])
        await settle { s.queue.job(for: chapter.id)?.state == .failed }

        var saves = 0
        await #expect(throws: DiskFull.self) {
            _ = try await s.queue.chooseFile(for: chapter, from: try file("b.mp3")) {
                saves += 1
                if saves == 2 { throw DiskFull() }
                try $0.save()
            }
        }
        #expect(s.queue.job(for: chapter.id)?.state == .failed)
        #expect(s.queue.chosenFile(for: chapter.id)?.fileID == first.fileID)
        #expect(copies(in: s) == ["\(first.fileID.uuidString).mp3"])

        saves = 0
        let second = try await s.queue.chooseFile(for: chapter, from: try file("b.mp3")) {
            saves += 1
            try $0.save()
            guard saves == 2 else { return }
            let stored = ModelContext($0.container)
            #expect(try stored.fetch(FetchDescriptor<AudioJob>()).isEmpty)
            #expect(try stored.fetch(FetchDescriptor<ChosenAudioFile>()).map(\.originalName) == ["b.mp3"])
        }
        #expect(saves == 2)
        #expect(copies(in: s) == ["\(second.fileID.uuidString).mp3"])
    }

    @Test func playOnAChapterWithAChosenFileQueuesItsAlignmentAsListen() async throws {
        let s = try setup(chapters: 1)
        defer { finish(s) }
        let chapter = s.chapters[0]
        try await s.queue.chooseFile(for: chapter, from: try file())
        let gate = SpeechWorkTests.Gate()
        s.fake.onAlign = { _ in try await gate.wait() }
        s.library.session.play(chapter.id)
        let job = try #require(s.queue.job(for: chapter.id))
        #expect(job.intent == .align && job.priority == .listen)
        gate.release()
        await settle { s.queue.jobs().isEmpty }
    }

    // MARK: Leftovers

    @Test func copiesNoChoiceNamesAreSweptAtLaunch() async throws {
        let s = try setup(chapters: 1)
        defer { finish(s) }
        let chosen = try await s.queue.chooseFile(for: s.chapters[0], from: try file())
        let orphan = s.directory.appending(path: "\(UUID().uuidString).mp3")
        try Data("x".utf8).write(to: orphan)
        s.queue.sweepOrphanedCopies()
        #expect(copies(in: s) == ["\(chosen.fileID.uuidString).mp3"])
    }

    @Test func noCopyIsSweptWhenTheChoicesCannotBeRead() async throws {
        let s = try setup(chapters: 1)
        defer { finish(s) }
        let chosen = try await s.queue.chooseFile(for: s.chapters[0], from: try file())
        s.queue.willRead = { throw CocoaError(.fileReadUnknown) }
        s.queue.sweepOrphanedCopies()
        #expect(copies(in: s) == ["\(chosen.fileID.uuidString).mp3"])
    }
}
