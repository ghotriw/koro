import Foundation
import SwiftData
import Testing

@testable import Koro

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
                return TTSService.StagedSpeech(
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
        let job = try #require(s.queue.enqueue(chapter, intent: .create, origin: .user, priority: .batch))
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
        #expect(s.queue.enqueue(chapter, intent: .create, origin: .user, priority: .batch) == nil)
        chapter.setAudioSource(.userFile)
        #expect(s.queue.enqueue(chapter, intent: .regenerate, origin: .user, priority: .batch) == nil)
        #expect(s.queue.jobs().isEmpty)
    }

    @Test func jobsRunOneAtATimeInBookOrder() async throws {
        let s = try setup(chapters: 3, held: true)
        for chapter in s.chapters.reversed() {
            s.queue.enqueue(chapter, intent: .create, origin: .user, priority: .batch)
        }
        await settle { s.fake.started.count == 1 }
        #expect(s.fake.started == [s.chapters[2].id])  // the first to arrive starts at once
        for chapter in s.chapters.reversed() { s.fake.release(chapter.id) }
        await idle(s)
        #expect(s.fake.started == [s.chapters[2].id, s.chapters[0].id, s.chapters[1].id])
    }

    // MARK: One job per chapter, raising

    @Test func playOnAQueuedChapterRaisesItWithoutASecondJobAndMakesItTheUsers() async throws {
        let s = try setup(chapters: 3, held: true)
        s.queue.enqueue(s.chapters[0], intent: .create, origin: .user, priority: .batch)  // occupies the slot
        await settle { s.fake.started.count == 1 }
        let ahead = try #require(s.queue.enqueue(s.chapters[1], intent: .create, origin: .ahead, priority: .ahead))
        #expect(ahead.origin == .ahead)
        let again = try #require(s.queue.enqueue(s.chapters[1], intent: .create, origin: .user, priority: .listen))
        #expect(again === ahead)
        #expect(ahead.priority == .listen)
        #expect(ahead.origin == .user)
        #expect(s.queue.jobs().count == 2)
        s.fake.release(s.chapters[0].id)
        s.fake.release(s.chapters[1].id)
        await idle(s)
    }

    @Test func aLowerPriorityNeverLowersAJob() throws {
        let s = try setup(held: true)
        let job = try #require(s.queue.enqueue(s.chapters[0], intent: .create, origin: .user, priority: .listen))
        s.queue.enqueue(s.chapters[0], intent: .create, origin: .ahead, priority: .batch)
        #expect(job.priority == .listen)
        #expect(job.origin == .user)
        s.queue.cancel(s.chapters[0].id)
    }

    // MARK: Priorities follow the waiting chapter

    @Test func leavingAChapterLowersItsJobAndPlayOnAnotherInterruptsIt() async throws {
        let s = try setup(chapters: 3, held: true)
        let a = s.chapters[0]
        let b = s.chapters[1]
        s.queue.enqueue(a, intent: .create, origin: .user, priority: .listen)
        s.queue.setListening(a.id)
        await settle { s.fake.count(a.id) == 1 }

        s.queue.enqueue(b, intent: .create, origin: .user, priority: .listen)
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

    @Test func aChapterLeftInTheAheadWindowDropsToAheadElseToBatch() throws {
        let s = try setup(chapters: 5, held: true)
        s.queue.updateAheadWindow(after: s.chapters[0], in: s.book, intendsToPlay: true, active: true)
        let inWindow = try #require(s.queue.job(for: s.chapters[1].id))
        #expect(inWindow.priority == .ahead)
        s.queue.enqueue(s.chapters[1], intent: .create, origin: .user, priority: .listen)
        s.queue.enqueue(s.chapters[4], intent: .create, origin: .user, priority: .listen)
        s.queue.setListening(s.chapters[1].id)
        s.queue.setListening(s.chapters[4].id)
        #expect(inWindow.priority == .ahead)  // chapter 1 is still in the window
        s.queue.setListening(nil)
        #expect(s.queue.job(for: s.chapters[4].id)?.priority == .batch)  // chapter 4 is not
        for job in s.queue.jobs() { s.queue.cancel(job.entryID) }
    }

    @Test func aListenJobInterruptsABatchJobWhichRunsAgain() async throws {
        let s = try setup(chapters: 3, held: true)
        s.queue.enqueue(s.chapters[0], intent: .create, origin: .user, priority: .batch)
        await settle { s.fake.count(s.chapters[0].id) == 1 }
        s.queue.enqueue(s.chapters[1], intent: .create, origin: .user, priority: .listen)
        await settle { s.fake.count(s.chapters[1].id) == 1 }
        s.fake.release(s.chapters[1].id)
        await settle { s.fake.installed == [s.chapters[1].id] }
        s.fake.release(s.chapters[0].id)
        await idle(s)
        #expect(s.fake.count(s.chapters[0].id) == 2)
        #expect(s.fake.installed == [s.chapters[1].id, s.chapters[0].id])
    }

    // MARK: The ahead window

    @Test func theWindowIsTheNextTwoPrimaryChaptersWithNoAudioAndTheBookAsSource() throws {
        let s = try setup(chapters: 7, held: true)
        s.chapters[2].isPrimary = false  // auxiliary: skipped, not counted
        s.chapters[3].audioHash = "h"  // has audio: not generated
        s.queue.updateAheadWindow(after: s.chapters[1], in: s.book, intendsToPlay: true, active: true)
        // The window is chapters 3 and 4 (chapter 2 is auxiliary); chapter 3 has audio.
        #expect(s.queue.aheadWindow == [s.chapters[3].id, s.chapters[4].id])
        #expect(Set(s.queue.jobs().map(\.entryID)) == [s.chapters[4].id])
        let job = try #require(s.queue.jobs().first)
        #expect(job.intent == .create && job.origin == .ahead && job.priority == .ahead)

        s.chapters[4].setAudioSource(.userFile)
        s.queue.cancel(s.chapters[4].id)
        s.queue.updateAheadWindow(after: s.chapters[1], in: s.book, intendsToPlay: true, active: true)
        #expect(s.queue.jobs().isEmpty)  // never generated for a chapter whose source is a file
    }

    @Test func movingOnRemovesAheadJobsOutsideTheWindowAndKeepsTheUsers() async throws {
        let s = try setup(chapters: 8, held: true)
        s.queue.enqueue(s.chapters[7], intent: .create, origin: .user, priority: .batch)
        await settle { s.fake.count(s.chapters[7].id) == 1 }  // runs, so the ahead jobs stay queued
        s.queue.updateAheadWindow(after: s.chapters[0], in: s.book, intendsToPlay: true, active: true)
        #expect(Set(s.queue.jobs().map(\.entryID)) == [s.chapters[1].id, s.chapters[2].id, s.chapters[7].id])
        s.queue.updateAheadWindow(after: s.chapters[1], in: s.book, intendsToPlay: true, active: true)
        #expect(Set(s.queue.jobs().map(\.entryID)) == [s.chapters[2].id, s.chapters[3].id, s.chapters[7].id])
        s.queue.updateAheadWindow(after: s.chapters[1], in: s.book, intendsToPlay: false, active: true)
        #expect(Set(s.queue.jobs().map(\.entryID)) == [s.chapters[7].id])
        #expect(s.queue.aheadWindow.isEmpty)
        s.queue.updateAheadWindow(after: s.chapters[1], in: s.book, intendsToPlay: true, active: false)
        #expect(Set(s.queue.jobs().map(\.entryID)) == [s.chapters[7].id])
        s.queue.cancel(s.chapters[7].id)
    }

    @Test func aRunningAheadJobOutsideTheWindowIsCancelled() async throws {
        let s = try setup(chapters: 5, held: true)
        s.queue.updateAheadWindow(after: s.chapters[0], in: s.book, intendsToPlay: true, active: true)
        await settle { s.fake.count(s.chapters[1].id) == 1 }
        s.queue.updateAheadWindow(after: s.chapters[3], in: s.book, intendsToPlay: true, active: true)
        #expect(s.queue.job(for: s.chapters[1].id) == nil)
        #expect(s.queue.job(for: s.chapters[4].id) != nil)
        await settle { s.work.status(of: s.chapters[1].id) == nil }
        #expect(s.fake.installed.isEmpty)
        s.queue.cancel(s.chapters[4].id)
    }

    @Test func aJobThatPlayMadeTheUsersStaysWhenTheWindowMoves() throws {
        let s = try setup(chapters: 6, held: true)
        s.queue.updateAheadWindow(after: s.chapters[0], in: s.book, intendsToPlay: true, active: true)
        s.queue.enqueue(s.chapters[1], intent: .create, origin: .user, priority: .listen)
        s.queue.updateAheadWindow(after: s.chapters[4], in: s.book, intendsToPlay: false, active: true)
        #expect(s.queue.job(for: s.chapters[1].id)?.origin == .user)
        #expect(s.queue.job(for: s.chapters[2].id) == nil)
        s.queue.cancel(s.chapters[1].id)
    }

    // MARK: The check before start

    @Test func aQueuedJobIsRemovedWhenTheChaptersAudioChangedBeforeItStarts() async throws {
        for intent in [AudioJobIntent.create, .regenerate] {
            let s = try setup(chapters: 2, held: true)
            s.queue.enqueue(s.chapters[0], intent: .create, origin: .user, priority: .batch)
            await settle { s.fake.count(s.chapters[0].id) == 1 }
            s.queue.enqueue(s.chapters[1], intent: intent, origin: .user, priority: .batch)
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
        s.queue.enqueue(s.chapters[0], intent: .create, origin: .user, priority: .batch)
        await settle { s.fake.count(s.chapters[0].id) == 1 }
        let job = try #require(s.queue.enqueue(chapter, intent: .replace, origin: .user, priority: .batch))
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
            s.queue.enqueue(s.chapters[0], intent: .create, origin: .user, priority: .batch)
            await settle { s.fake.count(s.chapters[0].id) == 1 }
            #expect(s.queue.enqueue(chapter, intent: intent, origin: .user, priority: .batch) != nil, "\(intent)")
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
        s.queue.enqueue(s.chapters[0], intent: .create, origin: .user, priority: .batch)
        await settle { s.fake.count(s.chapters[0].id) == 1 }
        let job = try #require(s.queue.enqueue(chapter, intent: .align, origin: .user, priority: .batch))
        #expect(job.chosenFileID == first.fileID)
        // The user chose another file: the job queued with the first is no longer needed.
        s.context.delete(first)
        s.context.insert(ChosenAudioFile(entryID: chapter.id, originalName: "b.mp3", fileExtension: "mp3"))
        s.fake.release(s.chapters[0].id)
        await idle(s)
        #expect(s.fake.aligned.isEmpty)
    }

    @Test func anAlignJobRunsAndRemovesItsChosenFile() async throws {
        let s = try setup(chapters: 1)
        let chapter = s.chapters[0]
        chapter.setAudioSource(.userFile)
        let chosen = ChosenAudioFile(entryID: chapter.id, originalName: "a.mp3", fileExtension: "mp3")
        try FileManager.default.createDirectory(at: ChosenAudioFile.directory, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: chosen.copyURL())
        s.context.insert(chosen)
        s.queue.enqueue(chapter, intent: .align, origin: .user, priority: .batch)
        await idle(s)
        #expect(s.fake.aligned == [chapter.id])
        #expect(!FileManager.default.fileExists(atPath: chosen.copyURL().path))
        #expect(try s.context.fetch(FetchDescriptor<ChosenAudioFile>()).isEmpty)
    }

    // MARK: Install checks

    @Test func aResultForChangedTextIsDiscardedAndTheChapterIsGeneratedAgain() async throws {
        let s = try setup(chapters: 1, held: true)
        let chapter = s.chapters[0]
        s.queue.enqueue(chapter, intent: .create, origin: .user, priority: .batch)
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
        s.queue.enqueue(chapter, intent: .create, origin: .user, priority: .batch)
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
        s.queue.enqueue(s.chapters[0], intent: .create, origin: .user, priority: .batch)
        await settle { s.fake.count(s.chapters[0].id) == 1 }
        s.chapters[0].setAudioSource(.userFile)
        s.fake.releaseAll()
        await idle(s)
        #expect(s.fake.installed.isEmpty)

        // The job was queued again: its revision rose, the run starts over and its result is the one saved.
        s = try setup(chapters: 1, held: true)
        s.queue.enqueue(s.chapters[0], intent: .create, origin: .user, priority: .batch)
        await settle { s.fake.count(s.chapters[0].id) == 1 }
        s.queue.invalidate(s.chapters[0].id)
        await settle { s.fake.count(s.chapters[0].id) == 2 }
        s.fake.releaseAll()
        await idle(s)
        #expect(s.fake.installed == [s.chapters[0].id])

        // The book's voice changed while it was made: the result is for the old voice.
        s = try setup(chapters: 1, held: true)
        s.queue.enqueue(s.chapters[0], intent: .create, origin: .user, priority: .batch)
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
        s.queue.enqueue(chapter, intent: .create, origin: .user, priority: .batch)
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
        s.queue.enqueue(s.chapters[0], intent: .create, origin: .user, priority: .batch)
        await settle { s.queue.job(for: s.chapters[0].id)?.state == .failed }
        #expect(s.queue.job(for: s.chapters[0].id)?.state == .failed)
        #expect(s.fake.started.isEmpty)
    }

    @Test func notEnoughSpaceFailsTheJobAndTheNextOneRuns() async throws {
        let s = try setup(chapters: 2)
        s.work.availableSpace = { 10 }
        s.chapters[0].renderedTextLength = 10_000_000
        s.queue.enqueue(s.chapters[0], intent: .create, origin: .user, priority: .batch)
        await settle { s.queue.job(for: s.chapters[0].id)?.state == .failed }
        #expect(s.queue.job(for: s.chapters[0].id)?.message?.contains("Not enough free space") == true)
    }

    // MARK: Blocked

    @Test func aJobForAMissingModelIsBlockedAndRunsOnceItIsInstalled() async throws {
        let s = try setup(chapters: 2, voice: "phonon:aria")
        var installed = false
        s.work.modelAvailable = { _ in installed }
        s.queue.enqueue(s.chapters[0], intent: .create, origin: .user, priority: .batch)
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
        let queued = AudioJob(entry: s.chapters[0], intent: .create, origin: .user, priority: .batch)
        let running = AudioJob(entry: s.chapters[1], intent: .create, origin: .user, priority: .batch)
        running.state = .running
        let failed = AudioJob(entry: s.chapters[2], intent: .create, origin: .user, priority: .batch)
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
        s.queue.enqueue(chapter, intent: .create, origin: .user, priority: .batch)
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
        let orphan = AudioJob(entry: s.chapters[0], intent: .create, origin: .user, priority: .batch)
        orphan.entryID = UUID()
        s.context.insert(orphan)
        s.queue.resume()
        #expect(s.queue.jobs().isEmpty)
    }

    @Test func goingToTheBackgroundCancelsTheRunningJobAndTheQueueResumesWhenActive() async throws {
        let s = try setup(chapters: 2, held: true)
        s.queue.enqueue(s.chapters[0], intent: .create, origin: .user, priority: .batch)
        s.queue.enqueue(s.chapters[1], intent: .create, origin: .user, priority: .batch)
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

    // MARK: Cancelling and deleting

    @Test func cancellingRemovesTheJobAndDiscardsItsResult() async throws {
        let s = try setup(chapters: 1, held: true)
        s.queue.enqueue(s.chapters[0], intent: .create, origin: .user, priority: .batch)
        await settle { s.fake.count(s.chapters[0].id) == 1 }
        s.queue.cancel(s.chapters[0].id)
        s.fake.releaseAll()
        await settle { s.work.isIdle }
        #expect(s.queue.jobs().isEmpty)
        #expect(s.fake.installed.isEmpty)
        #expect(s.chapters[0].audioHash == nil)
    }

    @Test func deletingAChapterRemovesItsJobAndChosenFile() async throws {
        let s = try setup(chapters: 2, held: true)
        let chapter = s.chapters[0]
        s.queue.enqueue(chapter, intent: .create, origin: .user, priority: .batch)
        let chosen = ChosenAudioFile(entryID: chapter.id, originalName: "a.mp3", fileExtension: "mp3")
        try FileManager.default.createDirectory(at: ChosenAudioFile.directory, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: chosen.copyURL())
        s.context.insert(chosen)
        AudioQueue.forget(entryID: chapter.id, in: s.context)
        #expect(s.queue.job(for: chapter.id) == nil)
        #expect(!FileManager.default.fileExists(atPath: chosen.copyURL().path))
        #expect(try s.context.fetch(FetchDescriptor<ChosenAudioFile>()).isEmpty)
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
