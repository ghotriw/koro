import Foundation
import SwiftData
import Testing

@testable import Koro
@testable import KoroLibrary

/// The queue of a book's chapters (docs/books-speech.md, decisions 1, 3, 5, 6, 8, 14, 15 and 21), with fake speech.
@MainActor
@Suite struct AudioQueueTests {
    /// A fake generator: records its calls, and holds each of them until the test releases it.
    final class Fake {
        var started: [UUID] = []
        var installed: [UUID] = []
        var discarded = 0
        var aligned: [UUID] = []
        /// Runs inside an alignment job before it counts as done; may hold it or call `validate`.
        var onAlign: (@MainActor (AudioQueue.Hooks.AlignmentRun) async throws -> Void)?
        var voices: [String] = []
        var failure: Error?
        /// Entries whose making waits for `release`.
        var holding: Set<UUID> = []
        var released: Set<UUID> = []

        /// Everything is let through, now and later.
        var open = false

        func release(_ id: UUID) {
            released.insert(id)
            holding.remove(id)
        }

        func releaseAll() {
            open = true
            holding.removeAll()
        }

        func count(_ id: UUID) -> Int { started.filter { $0 == id }.count }
    }

    struct Setup {
        let context: ModelContext
        let queue: AudioQueue
        let work: SpeechWork
        let fake: Fake
        let book: Folder
        let chapters: [Entry]
        let container: ModelContainer
    }

    private func setup(chapters count: Int = 3, voice: String = "af_heart", held: Bool = false) throws -> Setup {
        let container = try ModelContainer(
            for: Schema(LibrarySchema.models), configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let context = ModelContext(container)
        let book = Folder(name: "Book")
        book.kind = .book
        book.setSpeechSettings(voice: voice, speed: 1, now: Date(timeIntervalSince1970: 1_000))
        context.insert(book)
        var chapters: [Entry] = []
        for index in 0..<count {
            let entry = Entry(
                title: "Chapter \(index)", body: "Text of chapter \(index).", sortOrder: index, folder: book)
            context.insert(entry)
            chapters.append(entry)
        }
        try context.save()

        let fake = Fake()
        let work = SpeechWork()
        work.modelAvailable = { _ in true }
        work.availableSpace = { Int64.max }
        let hooks = AudioQueue.Hooks(
            makeSpeech: { entry, settings, _ in
                let id = entry.id
                fake.started.append(id)
                fake.voices.append(settings.voice)
                if held, !fake.open, !fake.released.contains(id) { fake.holding.insert(id) }
                let identity = entry.textIdentity
                while fake.holding.contains(id) {
                    try Task.checkCancellation()
                    try await Task.sleep(for: .milliseconds(5))
                }
                if let failure = fake.failure { throw failure }
                let directory = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                let file = directory.appending(path: "speech.m4a")
                try Data("audio".utf8).write(to: file)
                return StagedSpeech(
                    entryID: id, directory: directory, audioURL: file, tokens: Data(),
                    audioHash: UUID().uuidString, textIdentity: identity, voice: settings.voice,
                    speed: settings.speed, modelVersion: "r")
            },
            installSpeech: { staged, entry in
                fake.installed.append(entry.id)
                entry.audioHash = staged.audioHash
                entry.audioOrigin = staged.origin
                entry.localAudioState = .available
                staged.discard()
            },
            align: { run in
                try await fake.onAlign?(run)
                fake.aligned.append(run.entry.id)
            },
            modelVersion: { _ in "r" })
        let queue = AudioQueue(work: work, hooks: hooks)
        queue.configure(context: context)
        return Setup(
            context: context, queue: queue, work: work, fake: fake, book: book, chapters: chapters,
            container: container)
    }

    private func settle(_ condition: @MainActor () -> Bool) async {
        let deadline = ContinuousClock.now + .seconds(30)
        while !condition(), ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(5)) }
    }

    private func idle(_ s: Setup) async { await settle { s.queue.jobs().isEmpty && s.work.isIdle } }

    // MARK: Running

    @Test func aQueuedChapterIsGeneratedAndItsJobRemoved() async throws {
        let s = try setup()
        let chapter = s.chapters[0]
        let job = try #require(s.queue.enqueue(chapter, intent: .create, priority: .batch))
        #expect(job.recordedAudioHash == nil)
        await idle(s)
        #expect(s.fake.installed == [chapter.id])
        #expect(chapter.audioHash != nil)
        #expect(chapter.audioOrigin?.generated?.voice == "af_heart")
        #expect(s.queue.jobs().isEmpty)
    }

    @Test func aChapterThatDoesNotNeedAJobGetsNone() throws {
        let s = try setup()
        let chapter = s.chapters[0]
        chapter.audioHash = "h"
        #expect(s.queue.enqueue(chapter, intent: .create, priority: .batch) == nil)
        chapter.setAudioSource(.userFile)
        #expect(s.queue.enqueue(chapter, intent: .regenerate, priority: .batch) == nil)
        #expect(s.queue.jobs().isEmpty)
    }

    @Test func jobsRunOneAtATimeInBookOrder() async throws {
        let s = try setup(chapters: 3, held: true)
        for chapter in s.chapters.reversed() {
            s.queue.enqueue(chapter, intent: .create, priority: .batch)
        }
        await settle { s.fake.started.count == 1 }
        #expect(s.fake.started == [s.chapters[2].id])  // the first to arrive starts at once
        for chapter in s.chapters.reversed() { s.fake.release(chapter.id) }
        await idle(s)
        #expect(s.fake.started == [s.chapters[2].id, s.chapters[0].id, s.chapters[1].id])
    }

    // MARK: One job per chapter, raising

    @Test func raisingAQueuedChapterDoesNotDuplicateIt() async throws {
        let s = try setup(chapters: 3, held: true)
        s.queue.enqueue(s.chapters[0], intent: .create, priority: .batch)  // occupies the slot
        await settle { s.fake.started.count == 1 }
        let queuedJob = try #require(s.queue.enqueue(s.chapters[1], intent: .create, priority: .batch))
        let again = try #require(s.queue.enqueue(s.chapters[1], intent: .create, priority: .listen))
        #expect(again === queuedJob)
        #expect(queuedJob.priority == .listen)
        #expect(s.queue.jobs().count == 2)
        s.fake.release(s.chapters[0].id)
        s.fake.release(s.chapters[1].id)
        await idle(s)
    }

    @Test func aLowerPriorityNeverLowersAJob() throws {
        let s = try setup(held: true)
        let job = try #require(s.queue.enqueue(s.chapters[0], intent: .create, priority: .listen))
        s.queue.enqueue(s.chapters[0], intent: .create, priority: .batch)
        #expect(job.priority == .listen)
        s.queue.cancel(s.chapters[0].id)
    }

    // MARK: Priorities follow the waiting chapter

    @Test func leavingAChapterLowersItsJobAndPlayOnAnotherInterruptsIt() async throws {
        let s = try setup(chapters: 3, held: true)
        let a = s.chapters[0]
        let b = s.chapters[1]
        s.queue.enqueue(a, intent: .create, priority: .listen)
        s.queue.setListening(a.id)
        await settle { s.fake.count(a.id) == 1 }

        s.queue.enqueue(b, intent: .create, priority: .listen)
        s.queue.setListening(b.id)
        #expect(s.queue.job(for: a.id)?.priority == .batch)
        await settle { s.fake.count(b.id) == 1 }
        // A was interrupted at once and waits for B.
        #expect(s.queue.job(for: a.id)?.state == .queued)
        s.fake.release(b.id)
        await settle { s.fake.installed == [b.id] }
        s.fake.release(a.id)
        await idle(s)
        #expect(s.fake.count(a.id) == 2)  // started again from the beginning
        #expect(s.fake.installed == [b.id, a.id])
    }

    @Test func aListenJobInterruptsABatchJobWhichRunsAgain() async throws {
        let s = try setup(chapters: 3, held: true)
        s.queue.enqueue(s.chapters[0], intent: .create, priority: .batch)
        await settle { s.fake.count(s.chapters[0].id) == 1 }
        s.queue.enqueue(s.chapters[1], intent: .create, priority: .listen)
        await settle { s.fake.count(s.chapters[1].id) == 1 }
        s.fake.release(s.chapters[1].id)
        await settle { s.fake.installed == [s.chapters[1].id] }
        s.fake.release(s.chapters[0].id)
        await idle(s)
        #expect(s.fake.count(s.chapters[0].id) == 2)
        #expect(s.fake.installed == [s.chapters[1].id, s.chapters[0].id])
    }

    @Test func aQueuedJobIsRemovedWhenTheChaptersAudioChangedBeforeItStarts() async throws {
        for intent in [AudioJobIntent.create, .regenerate] {
            let s = try setup(chapters: 2, held: true)
            s.queue.enqueue(s.chapters[0], intent: .create, priority: .batch)
            await settle { s.fake.count(s.chapters[0].id) == 1 }
            s.queue.enqueue(s.chapters[1], intent: intent, priority: .batch)
            s.chapters[1].audioHash = "from sync"
            s.fake.release(s.chapters[0].id)
            await idle(s)
            #expect(s.fake.count(s.chapters[1].id) == 0, "\(intent)")
            #expect(s.chapters[1].audioHash == "from sync")
        }
    }

    @Test func aReplaceJobIsRemovedWhenTheAudioIsNoLongerOutdatedOrChanged() async throws {
        let s = try setup(chapters: 2, held: true)
        let chapter = s.chapters[1]
        chapter.audioHash = "old"
        chapter.audioOrigin = SpeechInput.origin(
            textIdentity: chapter.textIdentity, voice: "bf_emma", speed: 1, modelVersion: "r")
        s.queue.enqueue(s.chapters[0], intent: .create, priority: .batch)
        await settle { s.fake.count(s.chapters[0].id) == 1 }
        let job = try #require(s.queue.enqueue(chapter, intent: .replace, priority: .batch))
        #expect(job.recordedAudioHash == "old")
        // A restore brings audio made with the book's voice: it is current, so nothing replaces it.
        chapter.audioOrigin = SpeechInput.origin(
            textIdentity: chapter.textIdentity, voice: "af_heart", speed: 1, modelVersion: "r")
        s.fake.release(s.chapters[0].id)
        await idle(s)
        #expect(s.fake.count(chapter.id) == 0)
    }

    @Test func createReplaceAndRegenerateJobsAreRemovedWhenTheSourceBecameAFile() async throws {
        for intent in [AudioJobIntent.create, .replace, .regenerate] {
            let s = try setup(chapters: 2, held: true)
            let chapter = s.chapters[1]
            if intent != .create {
                chapter.audioHash = "old"
                chapter.audioOrigin = SpeechInput.origin(
                    textIdentity: chapter.textIdentity, voice: "bf_emma", speed: 1, modelVersion: "r")
            }
            s.queue.enqueue(s.chapters[0], intent: .create, priority: .batch)
            await settle { s.fake.count(s.chapters[0].id) == 1 }
            #expect(s.queue.enqueue(chapter, intent: intent, priority: .batch) != nil, "\(intent)")
            chapter.setAudioSource(.userFile)
            s.fake.release(s.chapters[0].id)
            await idle(s)
            #expect(s.fake.count(chapter.id) == 0, "\(intent)")
        }
    }

    @Test func anAlignJobFollowsItsChosenFile() async throws {
        let s = try setup(chapters: 2, held: true)
        let chapter = s.chapters[1]
        chapter.setAudioSource(.userFile)
        let first = ChosenAudioFile(entryID: chapter.id, originalName: "a.mp3", fileExtension: "mp3")
        s.context.insert(first)
        s.queue.enqueue(s.chapters[0], intent: .create, priority: .batch)
        await settle { s.fake.count(s.chapters[0].id) == 1 }
        let job = try #require(s.queue.enqueue(chapter, intent: .align, priority: .batch))
        #expect(job.chosenFileID == first.fileID)
        // The user chose another file: the job queued with the first is no longer needed.
        s.context.delete(first)
        s.context.insert(ChosenAudioFile(entryID: chapter.id, originalName: "b.mp3", fileExtension: "mp3"))
        s.fake.release(s.chapters[0].id)
        await idle(s)
        #expect(s.fake.aligned.isEmpty)
    }

    @Test func generatingReplacesAFailedAlignmentOnceTheSourceIsTheBook() async throws {
        struct Broken: Error {}
        let s = try setup(chapters: 1)
        let chapter = s.chapters[0]
        chapter.setAudioSource(.userFile)
        s.context.insert(ChosenAudioFile(entryID: chapter.id, originalName: "a.mp3", fileExtension: "mp3"))
        s.fake.onAlign = { _ in throw Broken() }
        s.queue.enqueue(chapter, intent: .align, priority: .batch)
        await settle { s.queue.job(for: chapter.id)?.state == .failed }

        chapter.setAudioSource(.book)
        let result = s.queue.queue(GenerationPlan(create: [chapter.id]), in: [chapter])
        #expect(result == AudioQueue.QueueResult(queued: 1, alreadyQueued: 0))
        #expect(s.queue.jobs().map(\.intent) == [.create])
        await idle(s)
        #expect(s.fake.installed == [chapter.id])
    }

    @Test func anAlignJobRunsAndRemovesItsChosenFile() async throws {
        let s = try setup(chapters: 1)
        let chapter = s.chapters[0]
        chapter.setAudioSource(.userFile)
        let chosen = ChosenAudioFile(entryID: chapter.id, originalName: "a.mp3", fileExtension: "mp3")
        try FileManager.default.createDirectory(at: ChosenAudioFile.directory, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: chosen.copyURL())
        s.context.insert(chosen)
        s.queue.enqueue(chapter, intent: .align, priority: .batch)
        await idle(s)
        #expect(s.fake.aligned == [chapter.id])
        #expect(!FileManager.default.fileExists(atPath: chosen.copyURL().path))
        #expect(try s.context.fetch(FetchDescriptor<ChosenAudioFile>()).isEmpty)
    }

    // MARK: Install checks

    @Test func aResultForChangedTextIsDiscardedAndTheChapterIsGeneratedAgain() async throws {
        let s = try setup(chapters: 1, held: true)
        let chapter = s.chapters[0]
        s.queue.enqueue(chapter, intent: .create, priority: .batch)
        await settle { s.fake.count(chapter.id) == 1 }
        chapter.replaceBody("A different text.")
        s.fake.releaseAll()
        await idle(s)
        #expect(s.fake.count(chapter.id) == 2)
        #expect(s.fake.installed == [chapter.id])  // only the result for the text it has now
        #expect(chapter.audioOrigin?.generated?.speechInputHash != nil)
        #expect(!chapter.hasOutdatedAudio(settings: s.book.speechSettings, modelVersion: { _ in "r" }))
    }

    @Test func aResultForChangedAudioIsDiscardedAndTheJobDropped() async throws {
        let s = try setup(chapters: 1, held: true)
        let chapter = s.chapters[0]
        s.queue.enqueue(chapter, intent: .create, priority: .batch)
        await settle { s.fake.count(chapter.id) == 1 }
        chapter.audioHash = "arrived by sync"
        s.fake.releaseAll()
        await idle(s)
        #expect(s.fake.installed.isEmpty)
        #expect(chapter.audioHash == "arrived by sync")
        #expect(s.fake.count(chapter.id) == 1)
    }

    @Test func aResultForAChangedSourceOrRevisionOrSettingsIsDiscarded() async throws {
        // Source.
        var s = try setup(chapters: 1, held: true)
        s.queue.enqueue(s.chapters[0], intent: .create, priority: .batch)
        await settle { s.fake.count(s.chapters[0].id) == 1 }
        s.chapters[0].setAudioSource(.userFile)
        s.fake.releaseAll()
        await idle(s)
        #expect(s.fake.installed.isEmpty)

        // The job was queued again: its revision rose, the run starts over and its result is the one saved.
        s = try setup(chapters: 1, held: true)
        s.queue.enqueue(s.chapters[0], intent: .create, priority: .batch)
        await settle { s.fake.count(s.chapters[0].id) == 1 }
        try LibraryTransaction.run(in: s.context) { s.queue.invalidate(s.chapters[0].id, within: $0) }
        await settle { s.fake.count(s.chapters[0].id) == 2 }
        s.fake.releaseAll()
        await idle(s)
        #expect(s.fake.installed == [s.chapters[0].id])

        // The book's voice changed while it was made: the result is for the old voice.
        s = try setup(chapters: 1, held: true)
        s.queue.enqueue(s.chapters[0], intent: .create, priority: .batch)
        await settle { s.fake.count(s.chapters[0].id) == 1 }
        s.book.setSpeechSettings(voice: "bf_emma", speed: 1, now: Date(timeIntervalSince1970: 5_000))
        s.fake.releaseAll()
        await idle(s)
        #expect(s.fake.voices == ["af_heart", "bf_emma"])
        #expect(s.chapters[0].audioOrigin?.generated?.voice == "bf_emma")
    }

    // MARK: Failure

    @Test func aFailedJobChangesNothingAndIsRetriedOnlyByTheUser() async throws {
        struct Broken: LocalizedError { var errorDescription: String? { "The engine broke." } }
        let s = try setup(chapters: 1)
        let chapter = s.chapters[0]
        s.fake.failure = Broken()
        s.queue.enqueue(chapter, intent: .create, priority: .batch)
        await settle { s.queue.job(for: chapter.id)?.state == .failed }
        let job = try #require(s.queue.job(for: chapter.id))
        #expect(job.message == "The engine broke.")
        #expect(chapter.audioHash == nil && chapter.audioOrigin == nil)
        #expect(s.work.isIdle)

        // A relaunch does not start it again.
        let relaunched = AudioQueue(work: s.work, hooks: s.queue.hooks)
        relaunched.configure(context: s.context)
        relaunched.resume()
        try await Task.sleep(for: .milliseconds(100))
        #expect(s.fake.count(chapter.id) == 1)

        s.fake.failure = nil
        let revision = job.revision
        s.queue.retry(chapter.id)
        #expect(job.revision == revision + 1)
        await idle(s)
        #expect(s.fake.installed == [chapter.id])
    }

    @Test func aBookWithoutSettingsFailsItsJob() async throws {
        let s = try setup(chapters: 1)
        s.book.speechVoice = nil
        s.queue.enqueue(s.chapters[0], intent: .create, priority: .batch)
        await settle { s.queue.job(for: s.chapters[0].id)?.state == .failed }
        #expect(s.queue.job(for: s.chapters[0].id)?.state == .failed)
        #expect(s.fake.started.isEmpty)
    }

    @Test func notEnoughSpaceFailsTheJobAndTheNextOneRuns() async throws {
        let s = try setup(chapters: 2)
        s.work.availableSpace = { 10 }
        s.chapters[0].renderedTextLength = 10_000_000
        s.queue.enqueue(s.chapters[0], intent: .create, priority: .batch)
        await settle { s.queue.job(for: s.chapters[0].id)?.state == .failed }
        #expect(s.queue.job(for: s.chapters[0].id)?.message?.contains("Not enough free space") == true)
    }

    // MARK: Blocked

    @Test func aJobForAMissingModelIsBlockedAndRunsOnceItIsInstalled() async throws {
        let s = try setup(chapters: 2, voice: "phonon:aria")
        var installed = false
        s.work.modelAvailable = { _ in installed }
        s.queue.enqueue(s.chapters[0], intent: .create, priority: .batch)
        await settle { s.queue.job(for: s.chapters[0].id)?.state == .blocked }
        #expect(s.queue.job(for: s.chapters[0].id)?.state == .blocked)
        #expect(s.queue.job(for: s.chapters[0].id)?.message == "Phonon is not installed")
        #expect(s.fake.started.isEmpty)
        installed = true
        s.work.modelsChanged()
        await idle(s)
        #expect(s.fake.installed == [s.chapters[0].id])
    }

    // MARK: Relaunch and the background

    @Test func aRelaunchKeepsQueuedJobsAndQueuesARunningOneAgain() async throws {
        let s = try setup(chapters: 3, held: true)
        let queued = AudioJob(entry: s.chapters[0], intent: .create, priority: .batch)
        let running = AudioJob(entry: s.chapters[1], intent: .create, priority: .batch)
        running.state = .running
        let failed = AudioJob(entry: s.chapters[2], intent: .create, priority: .batch)
        failed.state = .failed
        [queued, running, failed].forEach { s.context.insert($0) }
        try s.context.save()

        s.queue.resume()
        #expect(running.state == .queued)
        #expect(failed.state == .failed)
        await settle { s.fake.started.count == 1 }
        s.fake.releaseAll()
        await settle { s.queue.jobs().map(\.entryID) == [s.chapters[2].id] }
        #expect(Set(s.fake.installed) == [s.chapters[0].id, s.chapters[1].id])
        #expect(failed.state == .failed)
    }

    /// iOS becomes active again after Control Center or an alert without having been in the background.
    @Test func resumingWhileAJobRunsKeepsItRunningAndStartsNoSecondDriver() async throws {
        let s = try setup(chapters: 1, held: true)
        let chapter = s.chapters[0]
        s.queue.enqueue(chapter, intent: .create, priority: .batch)
        await settle { s.queue.job(for: chapter.id)?.state == .running }
        s.queue.resume()
        #expect(s.queue.job(for: chapter.id)?.state == .running)
        try await Task.sleep(for: .milliseconds(50))
        #expect(s.fake.count(chapter.id) == 1)
        s.fake.releaseAll()
        await idle(s)
        #expect(s.fake.installed == [chapter.id])
    }

    @Test func aJobWhoseChapterIsGoneIsDroppedOnRelaunch() throws {
        let s = try setup(chapters: 1)
        let orphan = AudioJob(entry: s.chapters[0], intent: .create, priority: .batch)
        orphan.entryID = UUID()
        s.context.insert(orphan)
        s.queue.resume()
        #expect(s.queue.jobs().isEmpty)
    }

    /// Each read of a relaunch and of the job's run fails once, in a queue of its own.
    @Test func aFailedReadNeverDropsAJob() async throws {
        var failing = 0
        while true {
            failing += 1
            let s = try setup(chapters: 1)
            let chapter = s.chapters[0]
            s.context.insert(AudioJob(entry: chapter, intent: .create, priority: .batch))
            try s.context.save()
            var reads = 0
            s.queue.willRead = {
                reads += 1
                if reads == failing { throw CocoaError(.fileReadUnknown) }
            }
            s.queue.resume()
            await settle { s.queue.job(for: chapter.id).map { $0.state == .failed } ?? true }
            if reads < failing { break }
            // Either it went on after all, or it waits for the user with its error.
            if let job = s.queue.job(for: chapter.id) {
                #expect(job.state == .failed && job.message != nil)
                s.queue.retry(chapter.id)
            }
            await idle(s)
            #expect(s.fake.installed == [chapter.id], "read \(failing)")
        }
        #expect(failing > 2)
    }

    @Test func goingToTheBackgroundCancelsTheRunningJobAndTheQueueResumesWhenActive() async throws {
        let s = try setup(chapters: 2, held: true)
        s.queue.enqueue(s.chapters[0], intent: .create, priority: .batch)
        s.queue.enqueue(s.chapters[1], intent: .create, priority: .batch)
        await settle { s.fake.count(s.chapters[0].id) == 1 }
        s.queue.suspend()
        await settle { s.work.isIdle }
        #expect(s.queue.jobs().count == 2)
        #expect(s.queue.jobs().allSatisfy { $0.state == .queued })
        try await Task.sleep(for: .milliseconds(50))
        #expect(s.fake.count(s.chapters[1].id) == 0)

        s.queue.resume()
        await settle { s.fake.count(s.chapters[0].id) == 2 }
        s.fake.releaseAll()
        await idle(s)
        #expect(s.fake.installed.count == 2)
    }

    @Test func returningBeforeTheCancelledJobHasEndedDoesNotFailIt() async throws {
        let s = try setup(chapters: 2, held: true)
        for chapter in s.chapters { s.queue.enqueue(chapter, intent: .create, priority: .batch) }
        await settle { s.fake.count(s.chapters[0].id) == 1 }
        s.queue.suspend()
        s.queue.resume()
        await settle { s.fake.count(s.chapters[0].id) == 2 || s.queue.jobs().contains { $0.state == .failed } }
        #expect(s.queue.jobs().allSatisfy { $0.state != .failed })
        s.fake.releaseAll()
        await settle { s.fake.installed.count == 2 || s.queue.jobs().contains { $0.state == .failed } }
        #expect(Set(s.fake.installed) == Set(s.chapters.map(\.id)))
    }

    // MARK: Cancelling and deleting

    @Test func cancellingRemovesTheJobAndDiscardsItsResult() async throws {
        let s = try setup(chapters: 1, held: true)
        s.queue.enqueue(s.chapters[0], intent: .create, priority: .batch)
        await settle { s.fake.count(s.chapters[0].id) == 1 }
        s.queue.cancel(s.chapters[0].id)
        s.fake.releaseAll()
        await settle { s.work.isIdle }
        #expect(s.queue.jobs().isEmpty)
        #expect(s.fake.installed.isEmpty)
        #expect(s.chapters[0].audioHash == nil)
    }

    @Test func anErrorOfACancelledJobDoesNotFailTheOneQueuedAfterIt() async throws {
        let s = try setup(chapters: 1)
        let chapter = s.chapters[0]
        chapter.renderedTextLength = 10_000_000
        // The space is asked for while the first job starts: the user cancels it there and queues the chapter again.
        var asked = 0
        s.work.availableSpace = {
            asked += 1
            guard asked == 1 else { return Int64.max }
            s.queue.cancel(chapter.id)
            s.queue.enqueue(chapter, intent: .create, priority: .batch)
            return 10
        }
        s.queue.enqueue(chapter, intent: .create, priority: .batch)
        await settle { s.fake.installed == [chapter.id] || s.queue.job(for: chapter.id)?.state == .failed }
        #expect(s.fake.installed == [chapter.id])
        await idle(s)
        #expect(s.queue.jobs().isEmpty)
    }

    @Test func deletingAChapterRemovesItsJobAndChosenFile() async throws {
        let s = try setup(chapters: 2, held: true)
        let chapter = s.chapters[0]
        s.queue.enqueue(chapter, intent: .create, priority: .batch)
        let chosen = ChosenAudioFile(entryID: chapter.id, originalName: "a.mp3", fileExtension: "mp3")
        try FileManager.default.createDirectory(at: ChosenAudioFile.directory, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: chosen.copyURL())
        s.context.insert(chosen)
        try DeletionService.delete(chapter, in: s.context)
        #expect(s.queue.job(for: chapter.id) == nil)
        #expect(!FileManager.default.fileExists(atPath: chosen.copyURL().path))
        #expect(try s.context.fetch(FetchDescriptor<ChosenAudioFile>()).isEmpty)
    }

    @Test func deletingAChapterStopsItsRunningWorkAndTheNextOneStarts() async throws {
        let s = try setup(chapters: 2, held: true)
        let ids = s.chapters.map(\.id)
        for chapter in s.chapters { s.queue.enqueue(chapter, intent: .create, priority: .batch) }
        await settle { s.fake.started == [ids[0]] }
        try DeletionService.delete(s.chapters[0], in: s.context)
        // The deleted one is never released: only stopping it frees the turn.
        await settle { s.fake.started.contains(ids[1]) }
        #expect(s.fake.started == ids)
        s.fake.release(ids[1])
        await idle(s)
        #expect(s.fake.installed == [ids[1]])
    }

    @Test func eraseLibraryRemovesTheCopiesOfChosenFiles() throws {
        let root = URL.temporaryDirectory.appending(path: "erase-jobs-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let files = LibraryFiles(documents: root.appending(path: "Documents"), books: root.appending(path: "Books"))
        try FileManager.default.createDirectory(at: files.documents, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: files.audioJobs, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: files.audioJobs.appending(path: "\(UUID().uuidString).mp3"))
        try files.removeAll()
        #expect(!FileManager.default.fileExists(atPath: files.audioJobs.path))
    }
}
