import AVFoundation
import BookImport
import Foundation
import Observation
import SwiftData
import SwiftUI
import Testing

@testable import Koro
@testable import KoroLibrary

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
        #expect(decide() == .stream)
        #expect(decide(job: (.queued, nil)) == .stream)
        #expect(decide(hash: "h", state: .missing, job: (.running, nil)) == .stream)
        #expect(decide(hash: "h", state: .evicted, job: (.failed, "x")) == .stream)
        #expect(decide(source: .userFile, job: (.running, nil)) == .waitForJob)
        #expect(decide(source: .userFile, job: (.failed, "Boom")) == .failed("Boom"))
        #expect(decide(hash: "h", state: .missing, source: .userFile, chosen: true) == .missing(.align))
        #expect(decide(hash: "h", state: .evicted, source: .userFile) == .freed(.nothing))
        #expect(decide(source: .userFile, chosen: true) == .align)
        #expect(decide(source: .userFile) == .chooseFile)
    }

    @Test func aPreviewOfAChapterWithoutAudioAsksForNothing() async throws {
        let library = try BookLibrary(chapters: [.silent], speech: true)
        defer { library.cleanUp() }
        library.session.prepare(library.entries[0].id)
        try await Task.sleep(for: .milliseconds(100))
        #expect(library.session.state == .waiting)
        #expect(library.queue?.jobs().isEmpty == true)
    }

    @Test func liveSpeechDoesNotMaskGenerationProgress() {
        #expect(!WaitingStatus(decision: .stream).reportsAudioJob(liveSpeech: false))
        let blocked = WaitingStatus(decision: .blocked("Missing model"))
        #expect(!blocked.reportsAudioJob(liveSpeech: true))
        #expect(blocked.reportsAudioJob(liveSpeech: false))
        #expect(WaitingStatus(decision: .waitForJob).reportsAudioJob(liveSpeech: false))
        #expect(WaitingStatus(decision: .failed("Error")).reportsAudioJob(liveSpeech: false))
    }

    @Test func freedAudioIsOfferedOnlyWhenASyncCanBringIt() {
        var status = WaitingStatus(decision: .freed(.nothing))
        #expect(status.actions == [.fetch])
        status.syncObstacle = "Turn it on."
        #expect(status.actions.isEmpty && status.text.hasSuffix("Turn it on."))
        status.decision = .missing(.nothing)
        #expect(!status.text.contains("next sync"))
    }

    @Test func aChapterWhoseAudioIsElsewhereTellsWhyASyncDoesNotBringIt() async throws {
        let library = try BookLibrary(chapters: [.silent])
        let controller = FakeSync()
        let session = PlaybackSession(
            context: library.context, publishesNowPlaying: false, defaults: library.defaults,
            syncObstacle: { controller.obstacle })
        defer {
            session.shutDown()
            library.cleanUp()
        }
        let chapter = library.entries[0]
        chapter.setAudioSource(.userFile)
        chapter.audioHash = "made elsewhere"
        session.play(chapter.id)
        #expect(session.waitingStatus?.decision == .missing(.nothing))
        #expect(session.waitingStatus?.syncObstacle == nil)

        // The screens follow the obstacle though the player does not move.
        await confirmation { changed in
            withObservationTracking {
                _ = session.waitingStatus
            } onChange: {
                changed()
            }
            controller.obstacle = "Turn on Sync Audio."
        }
        #expect(session.waitingStatus?.text.hasSuffix("Turn on Sync Audio.") == true)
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

    @Test func playSpeaksFromTheChosenWordWithoutInstallingOrQueueingAudio() async throws {
        let library = try BookLibrary(chapters: [.silent, .silent], speech: true)
        let session = library.session
        defer {
            session.shutDown()
            library.cleanUp()
        }
        let chapter = library.entries[0]
        session.play(chapter.id, fromTextOffset: 11)
        let speech = try #require(session.liveSpeech)
        try await library.wait { session.state == .ready }
        #expect(speech.buffer.position >= 5 * SpeechBuffer.hz)
        #expect(speech.offset == 11)
        #expect(library.folder.readingPlace?.offset == 11)
        #expect(library.queue?.jobs().isEmpty == true)
        #expect(chapter.audioFileURL == nil)
        session.play(library.entries[1].id)
        #expect(speech.buffer.available.isEmpty)
        #expect(session.liveSpeech?.offset == 0)
    }

    @Test func continuousPlaybackPassesOverAChapterWithoutText() async throws {
        let library = try BookLibrary(chapters: [.silent, .silent, .silent, .silent], speech: true)
        let session = library.session
        defer {
            session.shutDown()
            library.cleanUp()
        }
        for index in [1, 3] {
            library.entries[index].body = ""
            library.entries[index].recordBodyIdentity()
        }
        session.rate = 1
        session.synthesize = { text, _, _, stream in
            stream.audio(Array(repeating: 0, count: 4800))
            stream.completed(.init(source: 0..<text.utf16.count, frames: 0..<4800, words: []))
            return text.utf16.count
        }
        session.play(library.entries[0].id)
        // The short chapters end by themselves, the last one with text at the end of the book.
        try await library.wait { session.entryID == library.entries[2].id }
        #expect(!session.hasNeighbour(.forward))
        let last = library.entries[2]
        try await library.wait { last.finishedAt != nil }
        #expect(session.entryID == last.id)
        #expect(library.folder.readingPlace?.entryID == last.id)
        #expect(library.folder.readingPlace?.offset == last.projection.text.utf16.count)
    }

    @Test func finishedSpeechIsNewerActivityThanReadingDuringIt() async throws {
        let library = try BookLibrary(chapters: [.silent], speech: true)
        let (session, folder, chapter) = (library.session, library.folder, library.entries[0])
        defer {
            session.shutDown()
            library.cleanUp()
        }
        let other = Folder(name: "Other")
        library.context.insert(other)
        let read = Entry(title: "Read", body: "alpha beta gamma delta", sortOrder: 0, folder: other)
        library.context.insert(read)
        try library.context.save()
        session.synthesize = { text, _, _, stream in
            stream.audio(Array(repeating: 0, count: 4800))
            stream.completed(.init(source: 0..<text.utf16.count, frames: 0..<4800, words: []))
            return text.utf16.count
        }
        // The rate of the test library is so low that the chapter does not end before it is raised.
        session.play(chapter.id)
        try await library.wait { session.state == .ready }
        session.readOn(to: BookPlace(chapter: read.id, offset: 6))
        session.settleReading()
        #expect(chapter.finishedAt == nil)
        #expect([folder, other].byLastActivity().first?.id == other.id)

        session.rate = 1
        try await library.wait { session.state == .finished }
        #expect([folder, other].byLastActivity().first?.id == folder.id)
        #expect(!library.context.hasChanges)
    }

    @Test func streamHighlightsAndSavesOnlyProjectedTextAcrossPauseAndRestart() async throws {
        let library = try BookLibrary(chapters: [.silent], speech: true)
        let session = library.session
        defer {
            session.shutDown()
            library.cleanUp()
        }
        let chapter = library.entries[0]
        chapter.body = "An 🍏 **café** before dawn."
        let text = chapter.projection.text as NSString
        let target = text.range(of: "before")
        let model = PlaybackViewModel(entry: chapter)
        model.bind(to: session)
        model.seekToWord(at: target)
        try await library.wait { model.activeRange == target }
        session.pause()
        #expect(chapter.readingPlace == target.location)
        #expect(chapter.lastPosition == nil)
        #expect(library.folder.readingPlace?.offset == target.location)
        #expect(!session.nowPlayingCanSeek)
        #expect(session.duration == nil)
        #expect(model.speechProgress == Double(target.location) / Double(text.length))
        session.shutDown()
        session.play(chapter.id)
        #expect(session.liveSpeech?.offset == target.location)
        session.pause()
        chapter.recordReadingPlace(offset: 0)
        try library.context.save()
        try await library.wait { session.liveSpeech?.offset == 0 }
    }

    @Test func syncedEndSurvivesBackgroundSaveUntilExplicitReplay() async throws {
        let library = try BookLibrary(chapters: [.silent], speech: true)
        let session = library.session
        defer {
            session.shutDown()
            library.cleanUp()
        }
        let chapter = library.entries[0]
        let length = chapter.projection.text.utf16.count
        session.play(chapter.id, fromTextOffset: 6)
        session.pause()
        chapter.recordReadingPlace(offset: length)
        let synced = chapter.position
        try library.context.save()
        try await library.wait { session.liveSpeech?.offset == length }
        session.sceneDidChange(to: .background)
        #expect(chapter.position == synced)
        #expect(!session.playWhenReady)

        session.play()
        #expect(session.liveSpeech?.offset == 0)
        #expect(library.folder.readingPlace?.offset == 0)
        try await library.wait { session.state == .ready }
    }

    @Test func rewindIntoLeadingSilenceSavesFirstRetainedWord() async throws {
        let library = try BookLibrary(chapters: [.silent], speech: true)
        let session = library.session
        defer {
            session.shutDown()
            library.cleanUp()
        }
        let chapter = library.entries[0]
        session.synthesize = { text, _, _, stream in
            let frames = 10 * SpeechBuffer.hz
            let words = [
                WordToken(word: "beta", nsRange: NSRange(location: 6, length: 4), startTime: 2, endTime: 4),
                WordToken(word: "gamma", nsRange: NSRange(location: 11, length: 5), startTime: 5, endTime: 8),
            ]
            stream.audio(Array(repeating: 0, count: frames))
            stream.completed(.init(source: 0..<text.utf16.count, frames: 0..<frames, words: words))
            return text.utf16.count
        }
        session.play(chapter.id, fromTextOffset: 11)
        try await library.wait { session.state == .ready }
        session.pause()
        let speech = try #require(session.liveSpeech)
        session.skip(by: -4)
        #expect(session.liveSpeech === speech)
        #expect(speech.activeRange == nil)
        #expect(speech.offset == 6)
        #expect(chapter.readingPlace == 6)
    }

    @Test func scrubbingAcrossUnicodeAndMarkdownUsesRenderedWordOffsets() throws {
        let library = try BookLibrary(chapters: [.silent], speech: true)
        let session = library.session
        defer {
            session.shutDown()
            library.cleanUp()
        }
        let chapter = library.entries[0]
        chapter.body = "**Cafe\u{301}** 👩‍💻.\n\nNext word."
        session.play(chapter.id)
        let speech = try #require(session.liveSpeech)
        let text = chapter.projection.text as NSString
        let emoji = text.range(of: "👩‍💻")
        let next = text.range(of: "Next")
        #expect(speech.wordOffset(near: 4) == 0)
        #expect(speech.wordOffset(near: emoji.location + 1) == speech.wordOffset(near: emoji.location))
        #expect(speech.wordOffset(near: next.location - 1) == next.location)
    }

    @Test func repeatedScrubsRestartSpeechAtTheLastRequestedWord() async throws {
        let library = try BookLibrary(chapters: [.silent], speech: true)
        let session = library.session
        defer {
            session.shutDown()
            library.cleanUp()
        }
        let chapter = library.entries[0]
        chapter.body = "alpha beta.  Gamma delta."
        let model = PlaybackViewModel(entry: chapter)
        model.bind(to: session)
        session.play(chapter.id)
        let original = try #require(session.liveSpeech)
        #expect(original.wordOffset(near: 11) == 13)
        #expect(original.wordOffset(near: original.length) == 19)
        model.seekProgress(to: 0.8)
        model.seekProgress(to: 0.5)
        try await library.wait { session.state == .ready && session.liveSpeech?.activeRange != nil }
        #expect(session.liveSpeech !== original)
        #expect(session.liveSpeech?.activeRange?.location == 13)
        #expect(session.liveSpeech?.player.playing == true)
        model.seekProgress(to: 0.25)
        try await library.wait { session.liveSpeech?.player.playing == true }
        #expect(session.liveSpeech?.activeRange?.location == 6)
    }

    @Test func speechSeeksInBufferedPCMAndRestartsOutsideIt() async throws {
        let library = try BookLibrary(chapters: [.silent], speech: true)
        let session = library.session
        defer {
            session.shutDown()
            library.cleanUp()
        }
        let chapter = library.entries[0]
        chapter.body = "alpha beta gamma delta epsilon zeta eta theta"
        session.synthesize = { text, _, _, stream in
            let frames = 10 * SpeechBuffer.hz
            stream.audio(Array(repeating: 0, count: frames))
            stream.completed(
                .init(
                    source: 0..<11, frames: 0..<frames,
                    words: TestAudio.evenWords(of: "alpha beta", duration: 10)))
            while !Task.isCancelled { try await Task.sleep(for: .seconds(1)) }
            throw CancellationError()
        }
        session.play(chapter.id)
        try await library.wait { session.state == .ready }
        let speech = try #require(session.liveSpeech)
        session.pause()
        session.seekSpeech(to: 7)
        #expect(session.liveSpeech === speech)
        #expect(speech.offset == 6)
        #expect(session.currentTime == 5)
        session.skip(by: -3)
        #expect(session.currentTime == 2)
        #expect(speech.offset == 0)
        session.skip(by: 16)
        #expect(session.liveSpeech !== speech)
        #expect(speech.buffer.available.isEmpty)
        #expect(session.liveSpeech?.offset == 17)
        #expect(chapter.readingPlace == 17)
        #expect(!session.playWhenReady)
    }

    @Test func pauseReleasesTheSlotAndResumeInterruptsGenerationOfTheSameChapter() async throws {
        let library = try BookLibrary(chapters: [.silent], speech: true)
        let session = library.session
        let queue = try #require(library.queue)
        let chapter = library.entries[0]
        defer {
            session.shutDown()
            queue.cancel(chapter.id)
            library.cleanUp()
        }
        session.play(chapter.id)
        let speech = try #require(session.liveSpeech)
        try await library.wait { session.state == .ready }
        let job = try #require(queue.enqueue(chapter, intent: .create, priority: .batch))
        try await library.wait { queue.work.status(of: chapter.id) == .waiting }
        #expect(library.fake.started.isEmpty)
        session.pause()
        let frames = speech.buffer.available
        #expect(!frames.isEmpty)
        try await library.wait { library.fake.started == [chapter.id] }
        session.play()
        try await library.wait { queue.work.status(of: speech.key) == .running }
        #expect(session.liveSpeech === speech)
        #expect(speech.buffer.available == frames)
        #expect(job.priority == .batch)
        #expect(queue.work.status(of: chapter.id) == .waiting)
        session.pause()
        try await library.wait { library.fake.started.count == 2 }
    }

    @Test func missingModelBlocksOnlyTheStreamUntilInstallation() async throws {
        let library = try BookLibrary(chapters: [.silent], speech: true)
        let session = library.session
        defer {
            session.shutDown()
            library.cleanUp()
        }
        let queue = try #require(library.queue)
        queue.work.modelAvailable = { _ in false }
        session.play(library.entries[0].id)
        let speech = try #require(session.liveSpeech)
        try await library.wait { queue.work.status(of: speech.key) == .blocked("Kokoro is not installed") }
        #expect(session.waitingNotice?.decision == .blocked("Kokoro is not installed"))
        #expect(queue.jobs().isEmpty)
        queue.work.modelAvailable = { _ in true }
        queue.work.modelsChanged()
        try await library.wait { session.state == .ready }
    }

    @Test func changingTheVoiceRestartsAtTheSpokenWord() async throws {
        let library = try BookLibrary(chapters: [.silent], speech: true)
        let session = library.session
        defer {
            session.shutDown()
            library.cleanUp()
        }
        session.play(library.entries[0].id, fromTextOffset: 11)
        try await library.wait { session.state == .ready }
        let original = try #require(session.liveSpeech)
        library.folder.setSpeechSettings(voice: "af_bella", speed: 1.2)
        try library.context.save()
        let replacement = try #require(session.liveSpeech)
        #expect(replacement !== original)
        #expect(replacement.offset == 11)
        #expect(replacement.settings.voice == "af_bella")
        #expect(replacement.settings.speed == 1.2)
        #expect(original.buffer.available.isEmpty)
        try await library.wait { session.state == .ready }
    }

    @Test func nextUsesThePreparedStreamAndStartsItAtTheBeginning() async throws {
        let library = try BookLibrary(chapters: [.audio, .silent], speech: true)
        let session = library.session
        defer {
            session.shutDown()
            library.cleanUp()
        }
        library.entries[1].recordReadingPlace(offset: 11)
        // The chapter lasts 25 s: it must not end while other tests hold the main actor.
        session.rate = 0.04
        session.play(library.entries[0].id)
        try await library.wait { session.preparedSpeech?.buffer.continuation != nil }
        let prepared = try #require(session.preparedSpeech)

        session.seek(to: 0.5)
        #expect(!session.requestMove(.forward))
        #expect(session.confirmPendingMove())

        #expect(session.entryID == library.entries[1].id)
        #expect(session.liveSpeech === prepared)
        #expect(prepared.offset == 0)
    }

    @Test func nextToAnUnpreparedStreamStartsAtTheBeginning() async throws {
        let library = try BookLibrary(chapters: [.audio, .silent], speech: true)
        let session = library.session
        defer {
            session.shutDown()
            library.cleanUp()
        }
        library.entries[1].recordReadingPlace(offset: 11)
        session.play(library.entries[0].id)
        try await library.settle()

        session.moveConfirmingIfAsked(.forward)

        #expect(session.liveSpeech?.offset == 0)
    }

    @Test func previousToAStreamStartsAtTheBeginning() async throws {
        let library = try BookLibrary(chapters: [.silent, .audio], speech: true)
        let session = library.session
        defer {
            session.shutDown()
            library.cleanUp()
        }
        library.entries[0].recordReadingPlace(offset: 11)
        session.play(library.entries[1].id)
        try await library.settle()

        session.moveConfirmingIfAsked(.backward)

        #expect(session.entryID == library.entries[0].id)
        #expect(session.liveSpeech?.offset == 0)
    }

    @Test func aStreamPastOnePercentAsksAndDecliningKeepsItPlaying() async throws {
        let library = try BookLibrary(chapters: [.silent, .silent], speech: true)
        let session = library.session
        defer {
            session.shutDown()
            library.cleanUp()
        }
        session.play(library.entries[0].id)
        session.seekSpeech(to: 5)
        let speech = try #require(session.liveSpeech)
        #expect(session.chapterProgress >= PlaybackSession.confirmationProgress)
        let entry = session.entryID

        #expect(!session.requestMove(.forward))
        #expect(session.pendingMove?.direction == .forward)
        session.cancelPendingMove()

        #expect(session.pendingMove == nil)
        #expect(session.entryID == entry)
        #expect(session.liveSpeech === speech)
        #expect(session.playWhenReady)
    }

    @Test func continuousPlaybackStreamsTheNextChapterFromItsBeginning() async throws {
        let library = try BookLibrary(chapters: [.audio, .silent], speech: true)
        let session = library.session
        defer {
            session.shutDown()
            library.cleanUp()
        }
        library.entries[1].recordReadingPlace(offset: 3)
        session.play(library.entries[0].id)
        try await library.settle()
        try await library.endCurrentItem()

        #expect(session.entryID == library.entries[1].id)
        #expect(session.liveSpeech?.offset == 0)
    }

    @Test func continuousPlaybackEntersAStreamAndAnArrivingFileReplacesIt() async throws {
        let library = try BookLibrary(chapters: [.audio, .silent, .silent], speech: true)
        let session = library.session
        defer {
            session.shutDown()
            library.cleanUp()
        }
        session.play(library.entries[0].id)
        try await library.settle()
        try await library.endCurrentItem()
        let chapter = library.entries[1]
        #expect(session.entryID == chapter.id)
        let speech = try #require(session.liveSpeech)
        try await library.wait { session.state == .ready }
        try library.installAudio(in: chapter)
        #expect(session.liveSpeech == nil)
        #expect(speech.buffer.available.isEmpty)
        #expect(session.currentItem != nil)
        #expect(session.playWhenReady)
        #expect(library.queue?.jobs().isEmpty == true)
    }
}

extension BookSpeechPlaybackTests {
    @Test func aFullStreamCanBeReplacedDuringCancellationWithoutLateAudio() async throws {
        let library = try BookLibrary(chapters: [.silent, .silent], speech: true)
        let session = library.session
        defer {
            session.shutDown()
            library.cleanUp()
        }
        let normal = session.synthesize
        session.rate = 1
        var stale: SpeechStream?
        session.synthesize = { _, _, _, stream in
            stale = stream
            let second = [Float](repeating: 0, count: SpeechBuffer.hz)
            for _ in 0..<120 { stream.audio(second) }
            stream.completed(.init(source: 0..<5, frames: 0..<(120 * second.count), words: []))
            try await Task.sleep(for: .seconds(60))
            return 5
        }
        session.play(library.entries[0].id)
        let old = try #require(session.liveSpeech)
        try await library.wait { old.buffer.continuation == 5 }
        session.pause()
        session.synthesize = normal
        session.play(library.entries[1].id)
        stale?.audio([99])
        stale?.completed(.init(source: 5..<7, frames: 0..<1, words: []))
        try await library.wait { session.state == .ready }
        #expect(old.buffer.available.isEmpty)
        #expect(old.buffer.continuation == nil)
        #expect(session.liveSpeech?.buffer.continuation == library.entries[1].projection.text.utf16.count)
    }

    @Test func resumeUsesTheLastCommittedOffsetAfterAnInterruptedFill() async throws {
        let library = try BookLibrary(chapters: [.silent], speech: true)
        let session = library.session
        defer {
            session.shutDown()
            library.cleanUp()
        }
        session.rate = 1
        session.synthesize = { text, start, _, stream in
            if case .word = start {
                stream.audio([0, 0])
                stream.completed(.init(source: 0..<6, frames: 0..<2, words: []))
                stream.audio([0])
                try await Task.sleep(for: .seconds(60))
                return 6
            }
            guard case .resume(6) = start else { throw CocoaError(.fileReadCorruptFile) }
            stream.audio(Array(repeating: 0, count: SpeechBuffer.hz * 10))
            stream.completed(.init(source: 6..<text.utf16.count, frames: 0..<(SpeechBuffer.hz * 10), words: []))
            return text.utf16.count
        }
        session.play(library.entries[0].id)
        let speech = try #require(session.liveSpeech)
        try await library.wait { speech.buffer.continuation == 6 }
        session.pause()
        #expect(speech.buffer.available == 0..<2)
        session.play()
        try await library.wait { speech.buffer.continuation == library.entries[0].projection.text.utf16.count }
        #expect(speech.buffer.available.count == SpeechBuffer.hz * 10 + 2)
    }

    @Test func anUnboundedGroupCancelsSpeechAndReleasesTheSlot() async throws {
        let library = try BookLibrary(chapters: [.silent], speech: true)
        let session = library.session
        defer {
            session.shutDown()
            library.cleanUp()
        }
        session.synthesize = { _, _, _, stream in
            let second = [Float](repeating: 0, count: SpeechBuffer.hz)
            for _ in 0...120 { stream.audio(second) }
            try await Task.sleep(for: .seconds(60))
            return 0
        }
        session.play(library.entries[0].id)
        try await library.wait { session.state == .failed(.unplayable) && session.queue.work.isIdle }
        #expect(session.liveSpeech == nil)
        #expect(!session.playWhenReady)
    }

    @Test func filePreparesOnlyTheNextPrimaryStreamWithoutMovingThePlace() async throws {
        let library = try BookLibrary(chapters: [.audio, .auxiliary, .silent, .silent], speech: true)
        let session = library.session
        defer {
            session.shutDown()
            library.cleanUp()
        }
        let target = library.entries[2]
        target.recordReadingPlace(offset: 11)
        // The chapter lasts 25 s: it must not end while other tests hold the main actor.
        session.rate = 0.04
        session.play(library.entries[0].id)
        try await library.wait { session.preparedSpeech?.buffer.continuation != nil }
        let prepared = try #require(session.preparedSpeech)
        #expect(!prepared.player.playing)
        #expect(prepared.offset == 0)
        #expect(library.folder.readingPlace?.entryID == library.entries[0].id)
        #expect(library.queue?.jobs().isEmpty == true)
        #expect(target.audioFileURL == nil)
        try await library.endCurrentItem()
        #expect(session.entryID == target.id)
        #expect(session.liveSpeech === prepared)
        try await library.wait { prepared.player.playing }
    }

    @Test func streamHandsOffItsEngineAndReusesTheNextBufferAtTheBoundary() async throws {
        let library = try BookLibrary(chapters: [.silent, .silent, .audio], speech: true)
        let session = library.session
        defer {
            session.shutDown()
            library.cleanUp()
        }
        session.rate = 1
        session.play(library.entries[0].id)
        try await library.wait { session.preparedSpeech?.buffer.continuation != nil }
        let prepared = try #require(session.preparedSpeech)
        #expect(!prepared.player.playing)
        #expect(session.liveSpeech?.player.playing == true)
        session.skip(by: 9.8 - session.currentTime)
        try await library.wait { session.entryID == library.entries[1].id }
        #expect(session.liveSpeech === prepared)
        try await library.wait { session.preparedFile?.currentItem?.status == .readyToPlay }
        let file = try #require(session.preparedFile?.currentItem)
        session.skip(by: 9.8 - session.currentTime)
        try await library.wait { session.entryID == library.entries[2].id }
        #expect(session.currentItem === file)
        #expect(session.liveSpeech == nil)
    }

    @Test func pausingOrDisablingContinuousPlaybackDiscardsUpcomingSpeech() async throws {
        let library = try BookLibrary(chapters: [.silent, .silent], speech: true)
        let session = library.session
        defer {
            session.shutDown()
            library.cleanUp()
        }
        session.rate = 1
        session.play(library.entries[0].id)
        try await library.wait { session.preparedSpeech?.buffer.continuation != nil }
        let first = try #require(session.preparedSpeech)
        session.pause()
        try await library.wait { session.queue.work.isIdle }
        #expect(first.buffer.available.isEmpty)
        #expect(session.preparedSpeech == nil)
        session.play()
        try await library.wait { session.preparedSpeech?.buffer.continuation != nil }
        let second = try #require(session.preparedSpeech)
        library.folder.continuousPlayback = false
        try library.context.save()
        #expect(second.buffer.available.isEmpty)
        #expect(session.preparedSpeech == nil)
        #expect(session.entryID == library.entries[0].id)
    }

    @Test func anArrivingFileReplacesUpcomingSpeechButASavedPlaceDoesNot() async throws {
        let library = try BookLibrary(chapters: [.silent, .silent], speech: true)
        let session = library.session
        defer {
            session.shutDown()
            library.cleanUp()
        }
        let next = library.entries[1]
        session.rate = 0.25
        session.play(library.entries[0].id)
        try await library.wait { session.liveSpeech?.remainingTime != nil }
        #expect(session.preparedSpeech == nil)
        session.skip(by: 5)
        try await library.wait { session.preparedSpeech?.buffer.continuation != nil }
        let beforeRewind = try #require(session.preparedSpeech)
        session.skip(by: 0.5 - session.currentTime)
        try await library.wait { session.preparedSpeech == nil }
        #expect(beforeRewind.buffer.available.isEmpty)
        session.skip(by: 5)
        try await library.wait { session.preparedSpeech?.buffer.continuation != nil }
        let first = try #require(session.preparedSpeech)
        // The next chapter's own saved place does not matter: a book continues at its start.
        next.recordReadingPlace(offset: 11)
        try library.context.save()
        #expect(session.preparedSpeech === first)
        try library.installAudio(in: next)
        try await library.wait { session.preparedFile != nil }
        #expect(first.buffer.available.isEmpty)
        #expect(session.preparedSpeech == nil)
        session.next()
        #expect(session.entryID == next.id)
        #expect(session.currentItem != nil)
    }

    /// A book whose second chapter is being prepared and whose synthesis does not end until `release` is called.
    private func preparingLibrary() async throws -> (
        library: BookLibrary, speech: LiveSpeech, release: () -> Void
    ) {
        let library = try BookLibrary(chapters: [.silent, .silent, .silent], speech: true)
        let session = library.session
        let normal = session.synthesize
        let (held, release) = AsyncStream<Void>.makeStream()
        var calls = 0
        session.synthesize = { text, start, settings, stream in
            calls += 1
            if calls == 2 {
                // Like an engine that does not notice the cancellation: its result comes late.
                await Task { for await _ in held {} }.value
            }
            return try await normal(text, start, settings, stream)
        }
        session.rate = 1
        session.play(library.entries[0].id)
        try await library.wait { calls == 2 }
        return (library, try #require(session.preparedSpeech), { release.finish() })
    }

    @Test func movingToAnotherChapterDropsTheOneBeingPrepared() async throws {
        let (library, dropped, release) = try await preparingLibrary()
        let session = library.session
        defer {
            session.shutDown()
            library.cleanUp()
        }
        session.play(library.entries[2].id)
        #expect(session.preparedSpeech == nil)
        release()

        try await library.wait { session.state == .ready }
        #expect(session.entryID == library.entries[2].id)
        #expect(session.liveSpeech !== dropped)
        #expect(dropped.buffer.available.isEmpty)
        #expect(!dropped.player.playing)
    }

    @Test func dismissingThePlayerDropsTheChapterBeingPrepared() async throws {
        let (library, dropped, release) = try await preparingLibrary()
        let session = library.session
        defer {
            session.shutDown()
            library.cleanUp()
        }
        session.dismiss()
        #expect(session.preparedSpeech == nil)
        release()

        try await library.wait { session.queue.work.isIdle }
        #expect(session.state == .idle)
        #expect(session.liveSpeech == nil)
        #expect(dropped.buffer.available.isEmpty)
        #expect(!dropped.player.playing)
    }

    @Test func theNextChapterPlaysTheAudioThatReplacedThePreparedOne() async throws {
        let library = try BookLibrary(chapters: [.audio, .audio], speech: true)
        let session = library.session
        defer {
            session.shutDown()
            library.cleanUp()
        }
        let next = library.entries[1]
        // As above, the chapter must not end by itself.
        session.rate = 0.04
        session.play(library.entries[0].id)
        try await library.wait { session.preparedFile != nil }
        let replaced = try #require(session.preparedFile)
        try library.installAudio(in: next)
        #expect(session.preparedFile !== replaced)

        try await library.endCurrentItem()

        #expect(session.entryID == next.id)
        #expect(session.currentItem !== replaced.currentItem)
        let playing = try #require(session.currentItem?.asset as? AVURLAsset)
        #expect(playing.url == AudioLibrary.existingFile(for: next))
        #expect(session.playWhenReady)
    }

    @Test func failedPreparationDoesNotStopPlaybackAndTheNextChapterRetries() async throws {
        let library = try BookLibrary(chapters: [.silent, .silent], speech: true)
        let session = library.session
        defer {
            session.shutDown()
            library.cleanUp()
        }
        let normal = session.synthesize
        var calls = 0
        session.synthesize = { text, start, settings, stream in
            calls += 1
            if calls == 2 { throw CocoaError(.fileReadUnknown) }
            return try await normal(text, start, settings, stream)
        }
        session.rate = 1
        session.play(library.entries[0].id)
        try await library.wait { calls == 2 && session.preparedSpeech == nil }
        #expect(session.state == .ready)
        #expect(session.entryID == library.entries[0].id)
        session.next()
        try await library.wait { session.state == .ready }
        #expect(session.entryID == library.entries[1].id)
        #expect(calls == 3)
    }

    @Test func endOfStreamAdvancesToTheNextFile() async throws {
        let library = try BookLibrary(chapters: [.silent, .audio], speech: true)
        let session = library.session
        defer {
            session.shutDown()
            library.cleanUp()
        }
        session.rate = 1
        session.synthesize = { text, _, _, stream in
            stream.audio(Array(repeating: 0, count: 4800))
            stream.completed(.init(source: 0..<text.utf16.count, frames: 0..<4800, words: []))
            return text.utf16.count
        }
        session.play(library.entries[0].id)
        try await library.wait { session.currentItem != nil }
        #expect(session.entryID == library.entries[1].id)
        #expect(session.liveSpeech == nil)
        #expect(library.entries[0].finishedAt != nil)
        #expect(library.entries[0].readingPlace == library.entries[0].projection.text.utf16.count)
        #expect(session.nowPlayingCanSeek)
        #expect(session.playWhenReady)
    }
}

extension BookSpeechPlaybackTests {
    @Test(arguments: [false, true])
    func aMissingReferencedFilePreservesTheSelectedWord(prepared: Bool) throws {
        let library = try BookLibrary(chapters: [.audio], speech: true)
        let session = library.session
        defer {
            session.shutDown()
            library.cleanUp()
        }
        let chapter = library.entries[0]
        let model = PlaybackViewModel(entry: chapter)
        model.bind(to: session)
        model.wordTokens = TestAudio.evenWords(of: chapter.projection.text, duration: 10)
        chapter.recordReadingPlace(offset: 6)
        if prepared { session.prepare(chapter.id) }
        chapter.audioFileName = library.newFile().lastPathComponent
        model.togglePlayback(startingAt: 11)
        #expect(session.liveSpeech?.offset == 11)
        #expect(library.folder.readingPlace?.offset == 11)
    }

    @Test func installingAModelWhilePausedOffersPlayWithoutRestartingSpeech() async throws {
        let library = try BookLibrary(chapters: [.silent], speech: true)
        let session = library.session
        defer {
            session.shutDown()
            library.cleanUp()
        }
        let work = session.queue.work
        work.modelAvailable = { _ in false }
        session.play(library.entries[0].id)
        let speech = try #require(session.liveSpeech)
        try await library.wait { work.status(of: speech.key) == .blocked("Kokoro is not installed") }
        session.pause()
        try await library.wait { work.isIdle }
        work.modelAvailable = { _ in true }
        work.modelsChanged()
        #expect(session.waitingStatus?.decision == .stream)
        #expect(session.waitingNotice == nil)
        #expect(!session.playWhenReady)
        #expect(speech.buffer.available.isEmpty)
        #expect(work.isIdle)
        session.play()
        try await library.wait { session.state == .ready }
        #expect(session.liveSpeech === speech)
    }
}

@Observable
private final class FakeSync {
    var obstacle: String?
}
