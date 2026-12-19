import AVFoundation
import BookImport
import Foundation
import SwiftData
import SwiftUI
import Testing

@testable import Koro

/// Phase 4a, step 4: Play on a book's chapter by the rows of decision 7, waiting with the job's progress, starting
/// at the chosen place, and generating ahead.
@MainActor
@Suite struct BookSpeechPlaybackTests {
    // MARK: The rows of decision 7

    @Test func theFirstRowThatAppliesDecidesPlay() {
        func decide(
            fileHere: Bool = false, hash: String? = nil, state: LocalAudioState = .none,
            source: AudioSource = .book, chosen: Bool = false, job: (AudioJobState, String?)? = nil
        ) -> PlayDecision {
            PlayDecision.decide(
                fileHere: fileHere, audioHash: hash, localState: state, source: source, chosenFileHere: chosen,
                job: job.map { ($0.0, $0.1) })
        }
        // The file is here: it plays whatever its job is doing.
        #expect(decide(fileHere: true, hash: "h", state: .available, job: (.failed, "x")) == .play)
        #expect(decide(fileHere: true, hash: "h", state: .available, job: (.running, nil)) == .play)
        // No playable audio: the job decides, before anything about the audio.
        #expect(decide(job: (.queued, nil)) == .waitForJob)
        #expect(decide(hash: "h", state: .missing, job: (.running, nil)) == .waitForJob)
        #expect(decide(job: (.blocked, "Phonon is not installed")) == .blocked("Phonon is not installed"))
        #expect(decide(job: (.failed, "Boom")) == .failed("Boom"))
        // Audio missing or freed here.
        #expect(decide(hash: "h", state: .missing) == .missing(.generate))
        #expect(decide(hash: "h", state: .none) == .missing(.generate))
        #expect(decide(hash: "h", state: .missing, source: .userFile, chosen: true) == .missing(.align))
        #expect(decide(hash: "h", state: .missing, source: .userFile) == .missing(.nothing))
        #expect(decide(hash: "h", state: .evicted) == .freed(.generate))
        #expect(decide(hash: "h", state: .evicted, source: .userFile, chosen: true) == .freed(.align))
        // No audio at all.
        #expect(decide() == .generate)
        #expect(decide(source: .userFile, chosen: true) == .align)
        #expect(decide(source: .userFile) == .chooseFile)
    }

    @Test func playOnAChapterWithoutAudioQueuesItsGenerationAsListenAndPlaysWhenItArrives() async throws {
        let library = try BookLibrary(chapters: [.silent], speech: true)
        defer { library.cleanUp() }
        let session = library.session
        let queue = try #require(library.queue)
        let chapter = library.entries[0]

        session.play(chapter.id)
        #expect(session.state == .waiting)
        let job = try #require(queue.job(for: chapter.id))
        #expect(job.intent == .create && job.origin == .user && job.priority == .listen)
        try await library.wait { queue.job(for: chapter.id)?.state == .running }
        #expect(session.waitingStatus?.decision == .waitForJob)
        #expect(session.waitingStatus?.text == "Waiting for other audio" || session.waitingStatus?.fraction != nil)

        library.fake.releaseAll()
        try await library.wait { session.state == .ready || session.state == .preparing }
        try await library.settle()
        #expect(session.playWhenReady)
        #expect(session.entryID == chapter.id)
        #expect(queue.jobs().isEmpty)
        #expect(chapter.audioOrigin?.generated?.voice == "af_heart")
    }

    @Test func aPreviewOfAChapterWithoutAudioAsksForNothing() async throws {
        let library = try BookLibrary(chapters: [.silent], speech: true)
        defer { library.cleanUp() }
        library.session.prepare(library.entries[0].id)
        try await Task.sleep(for: .milliseconds(100))
        #expect(library.session.state == .waiting)
        #expect(library.queue?.jobs().isEmpty == true)
    }

    @Test func playOnAChapterWithAJobRaisesItWithoutASecondOne() async throws {
        let library = try BookLibrary(chapters: [.audio, .silent, .silent], speech: true)
        defer { library.cleanUp() }
        let queue = try #require(library.queue)
        let chapter = library.entries[2]
        let ahead = try #require(queue.enqueue(chapter, intent: .create, origin: .ahead, priority: .ahead))

        library.session.play(chapter.id)
        #expect(queue.jobs().filter { $0.entryID == chapter.id }.count == 1)
        #expect(ahead.priority == .listen)
        #expect(ahead.origin == .user)
        queue.cancel(chapter.id)
    }

    @Test func aBlockedJobIsShownWithItsReason() async throws {
        let library = try BookLibrary(chapters: [.silent], speech: true)
        defer { library.cleanUp() }
        let queue = try #require(library.queue)
        library.folder.setSpeechSettings(voice: "phonon:aria", speed: 1, now: Date(timeIntervalSince1970: 2_000))
        queue.work.modelAvailable = { _ in false }
        library.session.play(library.entries[0].id)
        try await library.wait { queue.job(for: library.entries[0].id)?.state == .blocked }
        #expect(library.session.waitingStatus?.decision == .blocked("Phonon is not installed"))
        #expect(library.session.waitingStatus?.text == "Phonon is not installed")
        queue.cancel(library.entries[0].id)
    }

    @Test func aFailedJobIsShownWithRetryWhichQueuesItAgain() async throws {
        let library = try BookLibrary(chapters: [.silent], speech: true)
        defer { library.cleanUp() }
        let queue = try #require(library.queue)
        let chapter = library.entries[0]
        let job = AudioJob(entry: chapter, intent: .create, origin: .user, priority: .listen)
        job.state = .failed
        job.message = "The engine broke."
        library.context.insert(job)

        library.session.play(chapter.id)
        #expect(library.session.waitingStatus?.decision == .failed("The engine broke."))
        #expect(library.session.waitingStatus?.actions == [.retry])
        #expect(library.fake.started.isEmpty)

        library.fake.releaseAll()
        library.session.performWaitingAction(.retry)
        try await library.wait { library.session.state == .ready || library.session.state == .preparing }
        #expect(chapter.audioHash != nil)
        #expect(queue.jobs().isEmpty)
    }

    @Test func missingAndFreedAudioWaitWithoutQueueingAndOfferGenerate() async throws {
        let library = try BookLibrary(chapters: [.silent, .silent], speech: true)
        defer { library.cleanUp() }
        let queue = try #require(library.queue)
        library.entries[0].audioHash = "h"
        library.entries[0].localAudioState = .missing
        library.session.play(library.entries[0].id)
        #expect(library.session.waitingStatus?.decision == .missing(.generate))
        #expect(library.session.waitingStatus?.actions == [.generate])
        #expect(library.session.waitingStatus?.text.contains("next sync") == true)
        #expect(queue.jobs().isEmpty)

        library.entries[1].audioHash = "h2"
        library.entries[1].localAudioState = .evicted
        library.session.play(library.entries[1].id)
        #expect(library.session.waitingStatus?.decision == .freed(.generate))
        #expect(queue.jobs().isEmpty)

        // Generate Again on a freed chapter: its audio is replaced by new audio.
        library.session.performWaitingAction(.generate)
        let job = try #require(queue.job(for: library.entries[1].id))
        #expect(job.intent == .regenerate && job.priority == .listen)
        queue.cancel(library.entries[1].id)
    }

    /// The user cancels the waited-for chapter's job on the audio screen: the session shows what to do, and does
    /// not queue the chapter again by itself.
    @Test func cancellingTheWaitedForJobLeavesTheSessionOfferingGenerate() async throws {
        let library = try BookLibrary(chapters: [.silent], speech: true)
        defer { library.cleanUp() }
        let session = library.session
        let queue = try #require(library.queue)
        let chapter = library.entries[0]
        session.play(chapter.id)
        try await library.wait { queue.job(for: chapter.id)?.state == .running }

        queue.cancel(chapter.id)
        try await Task.sleep(for: .milliseconds(100))
        #expect(queue.job(for: chapter.id) == nil)
        #expect(session.state == .waiting)
        #expect(session.waitingStatus?.decision == .generate)
        #expect(session.waitingStatus?.actions == [.generate])

        library.fake.releaseAll()
        session.performWaitingAction(.generate)
        let job = try #require(queue.job(for: chapter.id))
        #expect(job.intent == .create && job.priority == .listen)
        // The audio arrived and the session left the wait; whether the player then loads it is checked elsewhere.
        try await library.wait { chapter.audioHash != nil && session.state != .waiting }
        #expect(chapter.audioHash != nil)
    }

    @Test func aChapterWhoseSourceIsAFileIsNeverGenerated() async throws {
        let library = try BookLibrary(chapters: [.silent], speech: true)
        defer { library.cleanUp() }
        let queue = try #require(library.queue)
        let chapter = library.entries[0]
        chapter.setAudioSource(.userFile)
        library.session.play(chapter.id)
        #expect(library.session.waitingStatus?.decision == .chooseFile)
        #expect(queue.jobs().isEmpty)

        // With a file chosen here, its alignment is queued as listen.
        library.context.insert(ChosenAudioFile(entryID: chapter.id, originalName: "a.mp3", fileExtension: "mp3"))
        library.session.play(chapter.id)
        let job = try #require(queue.job(for: chapter.id))
        #expect(job.intent == .align && job.priority == .listen)
        queue.cancel(chapter.id)
    }

    // MARK: Moving on and priorities

    @Test func continuousPlaybackMovingToAChapterWithoutAudioQueuesItAsListen() async throws {
        let library = try BookLibrary(chapters: [.audio, .silent, .silent], speech: true)
        defer { library.cleanUp() }
        let session = library.session
        let queue = try #require(library.queue)
        session.play(library.entries[0].id)
        try await library.settle()
        try await library.endCurrentItem()

        #expect(session.entryID == library.entries[1].id)
        #expect(session.state == .waiting)
        let job = try #require(queue.job(for: library.entries[1].id))
        #expect(job.priority == .listen && job.origin == .user)
        queue.cancel(library.entries[1].id)
        queue.cancel(library.entries[2].id)
    }

    @Test func playOnAnotherChapterLowersTheJobOfTheOneLeft() async throws {
        let library = try BookLibrary(chapters: [.silent, .silent, .silent, .silent, .silent], speech: true)
        defer { library.cleanUp() }
        let session = library.session
        let queue = try #require(library.queue)
        session.play(library.entries[0].id)
        try await library.wait { queue.job(for: library.entries[0].id)?.priority == .listen }
        session.play(library.entries[4].id)
        try await library.wait { queue.job(for: library.entries[4].id)?.priority == .listen }
        // The window around the new chapter is empty (it is the last one), so the left chapter drops to batch.
        try await library.wait { queue.job(for: library.entries[0].id)?.priority == .batch }
        for job in queue.jobs() { queue.cancel(job.entryID) }
    }

    @Test func theChapterLeftDropsToAheadWhenItIsInTheNewWindow() async throws {
        let library = try BookLibrary(chapters: [.silent, .silent, .silent], speech: true)
        defer { library.cleanUp() }
        let session = library.session
        let queue = try #require(library.queue)
        session.play(library.entries[1].id)
        try await library.wait { queue.job(for: library.entries[1].id)?.priority == .listen }
        // Playing chapter 0 puts chapters 1 and 2 in the window: the window is computed before the hand-over.
        session.play(library.entries[0].id)
        try await library.wait { queue.job(for: library.entries[0].id)?.priority == .listen }
        try await library.wait { queue.job(for: library.entries[1].id)?.priority == .ahead }
        for job in queue.jobs() { queue.cancel(job.entryID) }
    }

    // MARK: Generating ahead

    @Test func whilePlayingTheNextTwoChaptersWithoutAudioAreGeneratedAhead() async throws {
        let library = try BookLibrary(chapters: [.audio, .silent, .silent, .silent], speech: true)
        defer { library.cleanUp() }
        let session = library.session
        let queue = try #require(library.queue)
        session.play(library.entries[0].id)
        try await library.wait { queue.jobs().count == 2 }
        #expect(Set(queue.jobs().map(\.entryID)) == [library.entries[1].id, library.entries[2].id])
        #expect(queue.jobs().allSatisfy { $0.origin == .ahead && $0.intent == .create })

        // Pausing ends the intent to play: the ahead jobs go.
        session.pause()
        try await library.wait { queue.jobs().isEmpty }
    }

    @Test func nothingIsGeneratedAheadWhileTheAppIsInactive() async throws {
        let library = try BookLibrary(chapters: [.audio, .silent, .silent], speech: true)
        defer { library.cleanUp() }
        let session = library.session
        let queue = try #require(library.queue)
        session.generatesAheadWhenInactive = false
        session.sceneDidChange(to: .background)
        session.play(library.entries[0].id)
        try await Task.sleep(for: .milliseconds(100))
        #expect(queue.jobs().isEmpty)
        session.sceneDidChange(to: .active)
        try await library.wait { queue.jobs().count == 2 }
        for job in queue.jobs() { queue.cancel(job.entryID) }
    }

    /// macOS keeps generating while the window is minimized or unfocused; iOS stops (decision 15).
    @Test(arguments: [ScenePhase.inactive, .background])
    func theWindowStaysWhenTheSceneLeavesActiveOnPlatformsThatKeepWorking(phase: ScenePhase) async throws {
        let library = try BookLibrary(chapters: [.audio, .silent, .silent], speech: true)
        defer { library.cleanUp() }
        let session = library.session
        let queue = try #require(library.queue)
        session.generatesAheadWhenInactive = true
        session.play(library.entries[0].id)
        try await library.wait { queue.jobs().count == 2 }
        session.sceneDidChange(to: phase)
        try await Task.sleep(for: .milliseconds(100))
        #expect(queue.jobs().count == 2)
        #expect(queue.aheadWindow.count == 2)
        for job in queue.jobs() { queue.cancel(job.entryID) }
    }

    @Test func theWindowEmptiesWhenTheSceneLeavesActiveOnPlatformsThatStop() async throws {
        let library = try BookLibrary(chapters: [.audio, .silent, .silent], speech: true)
        defer { library.cleanUp() }
        let session = library.session
        let queue = try #require(library.queue)
        session.generatesAheadWhenInactive = false
        session.play(library.entries[0].id)
        try await library.wait { queue.jobs().count == 2 }
        session.sceneDidChange(to: .background)
        try await library.wait { queue.jobs().isEmpty }
    }

    // MARK: The chosen place

    @Test func theChosenPlaceIsTheReadingPlaceWhileWaitingAndPlaybackStartsThereWhenAudioArrives() async throws {
        let library = try BookLibrary(chapters: [.silent], speech: true)
        defer { library.cleanUp() }
        let session = library.session
        let chapter = library.entries[0]
        let offset = (chapter.projection.text as NSString).range(of: "gamma").location
        #expect(offset > 0)

        session.play(chapter.id, fromTextOffset: offset)
        #expect(session.state == .waiting)
        // Not the start of the chapter, which is what the current seconds would give without timings.
        #expect(library.folder.readingPlace?.offset == offset)
        #expect(library.folder.readingPlace?.entryID == chapter.id)

        library.fake.releaseAll()
        try await library.wait { session.state == .ready || session.state == .preparing }
        try await library.settle()
        // "gamma" is the third of four words of a one-second chapter.
        #expect(abs(session.currentTime - 0.5) < 0.1)
        #expect(session.playWhenReady)
    }

    @Test func aChosenPlaceIsForgottenWhenTheSessionMovesToAnotherChapter() async throws {
        let library = try BookLibrary(chapters: [.silent, .silent], speech: true)
        defer { library.cleanUp() }
        let session = library.session
        session.play(library.entries[0].id, fromTextOffset: 12)
        session.play(library.entries[1].id)
        library.fake.releaseAll()
        try await library.wait { session.state == .ready || session.state == .preparing }
        try await library.settle()
        #expect(session.currentTime < 0.1)
        #expect(library.folder.readingPlace?.entryID == library.entries[1].id)
        #expect(library.folder.readingPlace?.offset == 0)
    }
}
