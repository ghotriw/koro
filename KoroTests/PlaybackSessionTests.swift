import AVFoundation
import Foundation
import NowPlaying
import SwiftData
import Testing

@testable import Koro
@testable import KoroLibrary

@MainActor
@Suite struct PlaybackSessionTests {
    @Test func playingThreeEntriesInARowEndsWithTheLast() throws {
        let library = try Library(count: 3)
        defer { library.cleanUp() }
        let session = library.session

        for entry in library.entries { session.play(entry.id) }

        #expect(session.entryID == library.entries[2].id)
        #expect(session.playWhenReady)
        #expect(session.state == .preparing)
    }

    @Test func endOfASupersededItemIsIgnored() async throws {
        let library = try Library(count: 2)
        defer { library.cleanUp() }
        let session = library.session
        session.play(library.entries[0].id)
        let first = try #require(session.currentItem)
        session.play(library.entries[1].id)

        NotificationCenter.default.post(name: AVPlayerItem.didPlayToEndTimeNotification, object: first)
        try await Task.sleep(for: .milliseconds(100))

        #expect(session.playWhenReady)
    }

    @Test func pausingKeepsTheAudioLoaded() async throws {
        let library = try Library(count: 1)
        defer { library.cleanUp() }
        let session = library.session
        session.play(library.entries[0].id)
        session.pause()

        try await settle(session)

        #expect(session.state == .ready)
        #expect(!session.playWhenReady)
    }

    @Test func preparingDoesNotTakeThePlayerFromPlayingAudio() throws {
        let library = try Library(count: 2)
        defer { library.cleanUp() }
        let session = library.session
        session.play(library.entries[0].id)

        session.prepare(library.entries[1].id)

        #expect(session.entryID == library.entries[0].id)
    }

    /// Opening another entry's reader must not change what the system's Play button starts.
    @Test func preparingDoesNotReplaceAPausedSessionThatWasPlayed() throws {
        let library = try Library(count: 2)
        defer { library.cleanUp() }
        let session = library.session
        session.play(library.entries[0].id)
        session.pause()

        session.prepare(library.entries[1].id)

        #expect(session.entryID == library.entries[0].id)
    }

    /// Opening a note in a reader without the player keeps the listener's audio; Play there starts at
    /// the note.
    @Test(arguments: [true, false])
    func noteInAnInactiveReaderIsKeptForItsNextPlay(sessionIsPlaying: Bool) throws {
        let library = try Library(count: 2)
        defer { library.cleanUp() }
        let session = library.session
        let (listened, noted) = (library.entries[0], library.entries[1])
        noted.audioHash = noted.audioHash ?? "audio"
        noted.setTimings(
            try JSONEncoder().encode([
                WordToken(word: "body", nsRange: NSRange(location: 0, length: 4), startTime: 0.5, endTime: 0.9)
            ]), for: noted.projection)
        session.play(listened.id)
        if !sessionIsPlaying { session.pause() }
        let reader = PlaybackViewModel(entry: noted)
        reader.attach(to: session, restorePosition: false)

        reader.show(NSRange(location: 0, length: 4))

        #expect(session.entryID == listened.id)
        #expect(session.playWhenReady == sessionIsPlaying)
        #expect(reader.currentTime == 0.5)
        #expect(reader.activeRange == NSRange(location: 0, length: 4))
        #expect(noted.lastPosition == nil)

        reader.togglePlayback()

        #expect(session.entryID == noted.id)
        #expect(session.playWhenReady)
        #expect(abs(session.currentTime - 0.5) < Self.positionTolerance)
    }

    /// Closing the reader of the playing entry leaves the session alone; the note's reader stays at its note.
    @Test func noteSurvivesTheListenersReaderClosing() throws {
        let library = try Library(count: 2)
        defer { library.cleanUp() }
        let session = library.session
        let (listened, noted) = (library.entries[0], library.entries[1])
        noted.lastPosition = 0.2
        noted.audioHash = noted.audioHash ?? "audio"
        noted.setTimings(
            try JSONEncoder().encode([
                WordToken(word: "body", nsRange: NSRange(location: 0, length: 4), startTime: 0.5, endTime: 0.9)
            ]), for: noted.projection)
        session.readerOpened(listened.id)
        session.play(listened.id)
        let reader = PlaybackViewModel(entry: noted)
        reader.attach(to: session, restorePosition: false)
        reader.show(NSRange(location: 0, length: 4))

        session.readerClosed(listened.id)

        #expect(session.entryID == listened.id)
        #expect(session.playWhenReady)
        #expect(reader.currentTime == 0.5)
        #expect(reader.activeRange == NSRange(location: 0, length: 4))

        reader.togglePlayback()

        #expect(session.entryID == noted.id)
        #expect(session.playWhenReady)
        #expect(abs(session.currentTime - 0.5) < Self.positionTolerance)
    }

    /// Opening a reader does not take the session from an entry the user started, playing or paused.
    @Test(arguments: [true, false])
    func openingAReaderKeepsTheEntryTheUserStarted(sessionIsPlaying: Bool) throws {
        let library = try Library(count: 2)
        defer { library.cleanUp() }
        let session = library.session
        let (started, other) = (library.entries[0], library.entries[1])
        session.play(started.id)
        if !sessionIsPlaying { session.pause() }
        let reader = PlaybackViewModel(entry: other)

        reader.attach(to: session, restorePosition: true)
        session.readerClosed(other.id)

        #expect(session.entryID == started.id)
        #expect(session.playWhenReady == sessionIsPlaying)
        #expect(session.hasMiniPlayer)
        #expect(!reader.isPlaying)
    }

    @Test func skippingInAnInactiveReaderDoesNotTakeThePlayer() throws {
        let library = try Library(count: 2)
        defer { library.cleanUp() }
        let session = library.session
        let (listened, other) = (library.entries[0], library.entries[1])
        other.lastPosition = 0.2
        session.play(listened.id)
        let reader = PlaybackViewModel(entry: other)
        reader.attach(to: session, restorePosition: true)

        reader.skip(by: 0.5)

        #expect(session.entryID == listened.id)
        #expect(session.playWhenReady)
        #expect(reader.currentTime == 0.7)

        reader.togglePlayback()

        #expect(session.entryID == other.id)
        #expect(abs(session.currentTime - 0.7) < Self.positionTolerance)
    }

    @Test func skippingPastTheEndInAnInactiveReaderKeepsTheEnd() async throws {
        let library = try Library(count: 2)
        defer { library.cleanUp() }
        let session = library.session
        session.play(library.entries[0].id)
        let reader = PlaybackViewModel(entry: library.entries[1])
        reader.attach(to: session, restorePosition: true)

        reader.skip(by: 30)
        reader.skip(by: 30)
        for _ in 0..<100 where reader.currentTime > 1 {
            try await Task.sleep(for: .milliseconds(20))
        }

        #expect(reader.currentTime == 1)
    }

    @Test func skippingPastTheEndStopsAtTheEnd() async throws {
        let library = try Library(count: 1)
        defer { library.cleanUp() }
        let session = library.session
        session.cue(library.entries[0].id, at: 30)

        session.prepare(library.entries[0].id)
        for _ in 0..<100 where session.duration == nil {
            try await Task.sleep(for: .milliseconds(20))
        }

        #expect(abs(session.currentTime - 1) < Self.positionTolerance)
    }

    /// The player reports the position it could seek to, not the saved one to the last digit.
    @Test func seekRoundingIsNotAMove() async throws {
        let library = try Library(count: 1)
        defer { library.cleanUp() }
        let session = library.session
        let entry = library.entries[0]
        entry.lastPosition = 0.5004
        entry.lastPositionUpdatedAt = .distantPast
        session.prepare(entry.id)
        for _ in 0..<100 where session.currentTime == 0.5004 {
            try await Task.sleep(for: .milliseconds(20))
        }

        session.savePosition()

        #expect(entry.lastPosition == 0.5004)
        #expect(entry.lastPositionUpdatedAt == .distantPast)
    }

    @Test func unchangedPositionIsNotWrittenBack() throws {
        let library = try Library(count: 2)
        defer { library.cleanUp() }
        let session = library.session
        let entry = library.entries[0]
        entry.lastPosition = 0.5
        session.prepare(entry.id)
        // A newer position arrives by sync while this one sits paused.
        entry.lastPosition = 0.8
        entry.lastPositionUpdatedAt = .distantFuture

        session.savePosition()
        session.prepare(library.entries[1].id)

        #expect(entry.lastPosition == 0.8)
        #expect(entry.lastPositionUpdatedAt == .distantFuture)
    }

    @Test func movedPositionIsSavedWhenTheEntryChanges() throws {
        let library = try Library(count: 2)
        defer { library.cleanUp() }
        let session = library.session
        session.prepare(library.entries[0].id)
        session.seek(to: 0.5)

        session.play(library.entries[1].id)

        #expect(library.entries[0].lastPosition == 0.5)
        #expect(library.entries[1].lastPosition == nil)
    }

    @Test func leavingTheReaderKeepsPlaying() throws {
        let library = try Library(count: 1)
        defer { library.cleanUp() }
        let session = library.session
        let id = library.entries[0].id
        session.readerOpened(id)
        session.play(id, at: 0.5)

        session.readerClosed(id)

        #expect(session.playWhenReady)
        #expect(session.entryID == id)
        #expect(session.hasMiniPlayer)
    }

    /// An entry that a reader only previewed goes with the reader and takes no mini-player.
    @Test func previewedEntryGoesWithItsReader() throws {
        let library = try Library(count: 1)
        defer { library.cleanUp() }
        let session = library.session
        let id = library.entries[0].id
        session.readerOpened(id)
        session.prepare(id)
        #expect(!session.hasMiniPlayer)

        session.readerClosed(id)

        #expect(session.state == .idle)
        #expect(session.entryID == nil)
    }

    // MARK: Saving the position

    @Test func playingPositionIsSavedEveryIntervalOnly() throws {
        let library = try Library(count: 2)
        defer { library.cleanUp() }
        let session = library.session
        let (first, second) = (library.entries[0], library.entries[1])
        session.play(first.id)

        // Unchanged: nothing to write even when the interval has passed.
        session.savePositionIfDue(at: .now + 16, generation: session.generation)
        #expect(first.lastPositionUpdatedAt == nil)

        // A load starting away from the saved place has not saved it yet.
        session.play(second.id, at: 0.7)
        session.savePositionIfDue(at: .now + 1, generation: session.generation)
        #expect(second.lastPosition == nil)
        session.savePositionIfDue(at: .now + 16, generation: session.generation)
        #expect(second.lastPosition == 0.7)
    }

    @Test func pausingSavesThePosition() throws {
        let library = try Library(count: 1)
        defer { library.cleanUp() }
        let session = library.session
        session.play(library.entries[0].id, at: 0.7)

        session.pause()

        #expect(library.entries[0].lastPosition == 0.7)
    }

    @Test func savingFromASupersededLoadIsDropped() throws {
        let library = try Library(count: 2)
        defer { library.cleanUp() }
        let session = library.session
        session.prepare(library.entries[0].id)
        let stale = session.generation
        session.play(library.entries[1].id, at: 0.7)

        session.savePosition(generation: stale)
        #expect(library.entries[1].lastPosition == nil)

        session.savePosition(generation: session.generation)
        #expect(library.entries[1].lastPosition == 0.7)
    }

    @Test func timingsAreNotDecodedForEveryPeriodicSave() throws {
        let library = try Library(count: 1)
        defer { library.cleanUp() }
        let session = library.session
        let entry = library.entries[0]
        entry.audioHash = entry.audioHash ?? "audio"
        entry.setTimings(
            try JSONEncoder().encode([
                WordToken(word: "body", nsRange: NSRange(location: 0, length: 4), startTime: 0.1, endTime: 0.4)
            ]), for: entry.projection)
        session.play(entry.id)
        let generation = session.generation

        for step in 1...5 {
            session.seek(to: Double(step) * 0.15)
            session.savePositionIfDue(at: .now + Double(step) * 16, generation: generation)
        }

        #expect(session.timingsDecodeCount == 1)
        // Past the last timed word, with no text left after it: the end of the text.
        #expect(entry.textOffset == 4)
        #expect(entry.lastPosition == 0.75)

        // New timings from sync are decoded again.
        entry.audioHash = entry.audioHash ?? "audio"
        entry.setTimings(
            try JSONEncoder().encode([
                WordToken(word: "body", nsRange: NSRange(location: 0, length: 4), startTime: 0.1, endTime: 0.9)
            ]), for: entry.projection)
        session.seek(to: 0.9)
        #expect(session.timingsDecodeCount == 2)
    }

    // MARK: Positions arriving by sync

    @Test func pausedSessionMovesToANewerSyncedPositionWithoutPlaying() throws {
        let library = try Library(count: 1)
        defer { library.cleanUp() }
        let session = library.session
        let entry = library.entries[0]
        session.play(entry.id, at: 0.2)
        session.pause()

        entry.lastPosition = 0.8
        entry.lastPositionUpdatedAt = .distantFuture
        try library.context.save()

        #expect(abs(session.currentTime - 0.8) < Self.positionTolerance)
        #expect(!session.playWhenReady)
        #expect(entry.lastPosition == 0.8)

        // Pausing again or leaving does not write the old place back.
        session.prepare(entry.id)
        #expect(entry.lastPositionUpdatedAt == .distantFuture)
    }

    @Test func playingSessionIgnoresASyncedPosition() throws {
        let library = try Library(count: 1)
        defer { library.cleanUp() }
        let session = library.session
        let entry = library.entries[0]
        session.play(entry.id)

        entry.lastPosition = 0.8
        entry.lastPositionUpdatedAt = .distantFuture
        try library.context.save()

        #expect(session.currentTime < 0.5)
        #expect(session.playWhenReady)
    }

    /// Its next save wins, however short the time played since the position arrived.
    @Test func pausingRightAfterASyncedPositionWritesThePlayingOne() throws {
        let library = try Library(count: 1)
        defer { library.cleanUp() }
        let session = library.session
        let entry = library.entries[0]
        session.play(entry.id)
        entry.lastPosition = 0.8
        entry.lastPositionUpdatedAt = .distantFuture
        try library.context.save()

        session.pause()
        try library.context.save()

        #expect(session.currentTime < 0.5)
        #expect(entry.lastPosition == session.currentTime)
        #expect(entry.lastPositionUpdatedAt != .distantFuture)
    }

    // MARK: Relaunch

    @Test func relaunchShowsTheLastPlayedEntryPaused() throws {
        let library = try Library(count: 2)
        defer { library.cleanUp() }
        library.session.play(library.entries[1].id, at: 0.5)
        library.session.pause()

        let relaunched = library.makeSession()
        relaunched.restoreLastEntry()

        #expect(relaunched.entryID == library.entries[1].id)
        #expect(!relaunched.playWhenReady)
        #expect(relaunched.hasMiniPlayer)
        #expect(abs(relaunched.currentTime - 0.5) < Self.positionTolerance)
        // A reader of another entry does not take it either.
        relaunched.prepare(library.entries[0].id)
        #expect(relaunched.entryID == library.entries[1].id)
    }

    @Test func relaunchDoesNotRestoreAnEntryThatIsGone() throws {
        let library = try Library(count: 1)
        defer { library.cleanUp() }
        library.session.play(library.entries[0].id)
        library.session.pause()
        try DeletionService.delete(library.entries[0], in: library.context)
        try library.context.save()

        let relaunched = library.makeSession()
        relaunched.restoreLastEntry()

        #expect(relaunched.state == .idle)
    }

    @Test func closingTheMiniPlayerAfterAFailureEmptiesTheSession() throws {
        let library = try Library(count: 1)
        defer { library.cleanUp() }
        let session = library.session
        let entry = library.entries[0]
        try FileManager.default.removeItem(at: try #require(entry.audioFileURL))
        session.play(entry.id)
        #expect(session.hasMiniPlayer)
        #expect(session.state == .failed(.missing))

        session.dismiss()

        #expect(session.state == .idle)
        #expect(!session.hasMiniPlayer)
        let relaunched = library.makeSession()
        relaunched.restoreLastEntry()
        #expect(relaunched.state == .idle)
    }

    @Test func newAudioKeepsThePauseAndRemovedAudioLeavesTheEntryToSpeech() throws {
        let library = try Library(count: 1)
        defer { library.cleanUp() }
        let session = library.session
        let entry = library.entries[0]
        session.prepare(entry.id)
        session.seek(to: 0.5)
        let previous = try #require(session.currentItem)

        try AudioLibrary.installTimed(
            library.silence(), as: library.newFile(), in: entry, hash: "new"
        ) { _ in }

        #expect(session.currentItem !== previous)
        #expect(abs(session.currentTime - 0) < Self.positionTolerance)
        #expect(!session.playWhenReady)

        session.play()
        AudioLibrary.removeAudio(from: entry)

        #expect(session.state == .waiting)
        #expect(session.failureMessage == nil)
        #expect(session.liveSpeech == nil)
        #expect(!session.playWhenReady)
    }

    /// A restore installs audio together with the position measured in it.
    @Test func newAudioStartsAtThePositionInstalledWithIt() throws {
        let library = try Library(count: 1)
        defer { library.cleanUp() }
        let session = library.session
        let entry = library.entries[0]
        session.prepare(entry.id)

        try AudioLibrary.installTimed(
            library.silence(), as: library.newFile(), in: entry, hash: "new"
        ) { $0.lastPosition = 0.5 }
        session.savePosition()

        #expect(abs(session.currentTime - 0.5) < Self.positionTolerance)
        #expect(entry.lastPosition == 0.5)
    }

    @Test func audioArrivingInAnOpenReaderIsLoadedPaused() throws {
        let library = try Library(count: 1)
        defer { library.cleanUp() }
        let session = library.session
        let entry = Entry(title: "No audio", body: "body")
        library.context.insert(entry)
        session.readerOpened(entry.id)

        try AudioLibrary.installTimed(
            library.silence(), as: library.newFile(), in: entry, hash: "new"
        ) { _ in }

        #expect(session.entryID == entry.id)
        #expect(!session.playWhenReady)
    }

    @Test func missingFileFails() throws {
        let library = try Library(count: 1)
        defer { library.cleanUp() }
        let entry = library.entries[0]
        try FileManager.default.removeItem(at: try #require(entry.audioFileURL))

        library.session.play(entry.id)

        #expect(library.session.state == .failed(.missing))
        #expect(!library.session.playWhenReady)
    }

    @Test func deletingTheEntryEmptiesTheSession() throws {
        let library = try Library(count: 1)
        defer { library.cleanUp() }
        library.session.play(library.entries[0].id)

        try DeletionService.delete(library.entries[0], in: library.context)
        try library.context.save()

        #expect(library.session.state == .idle)
        #expect(library.session.entryID == nil)
    }

    // MARK: Continuous playback

    @Test func endWithContinuousPlaybackOffFinishesTheEntry() async throws {
        let library = try Library(count: 2, inFolder: true)
        defer { library.cleanUp() }
        library.folder?.setContinuousPlayback(false)
        let session = library.session
        let first = library.entries[0]
        session.play(first.id)
        try await settle(session)

        try await endCurrentItem(of: session)

        #expect(session.state == .finished)
        #expect(session.entryID == first.id)
        #expect(!session.playWhenReady)
        #expect(session.hasMiniPlayer)
        #expect(first.finishedAt != nil)
        #expect(first.finishedUpdatedAt == first.finishedAt)
        #expect(first.lastPosition == 1)
    }

    @Test func endWithContinuousPlaybackOnPlaysTheNextEntry() async throws {
        let library = try Library(count: 3, inFolder: true)
        defer { library.cleanUp() }
        library.folder?.mergeContinuousPlayback(true, updatedAt: .now)
        let session = library.session
        let (first, second) = (library.entries[0], library.entries[1])
        session.play(first.id)
        try await settle(session)

        try await endCurrentItem(of: session)

        #expect(session.entryID == second.id)
        #expect(session.playWhenReady)
        #expect(session.hasMiniPlayer)
        #expect(first.finishedAt != nil)
        #expect(first.lastPosition == 1)
        #expect(second.finishedAt == nil)
        // The next entry is the one that resumes after a relaunch.
        let relaunched = library.makeSession()
        relaunched.restoreLastEntry()
        #expect(relaunched.entryID == second.id)
    }

    @Test func advanceKeepsAPausedWishToPlay() async throws {
        let library = try Library(count: 2, inFolder: true)
        defer { library.cleanUp() }
        library.folder?.mergeContinuousPlayback(true, updatedAt: .now)
        let session = library.session
        session.prepare(library.entries[0].id)
        try await settle(session)

        try await endCurrentItem(of: session)

        #expect(session.entryID == library.entries[1].id)
        #expect(!session.playWhenReady)
    }

    @Test func lastEntryEndingFinishesTheSession() async throws {
        let library = try Library(count: 2, inFolder: true)
        defer { library.cleanUp() }
        library.folder?.mergeContinuousPlayback(true, updatedAt: .now)
        let session = library.session
        let last = library.entries[1]
        session.play(last.id)
        try await settle(session)

        try await endCurrentItem(of: session)

        #expect(session.state == .finished)
        #expect(session.entryID == last.id)
        #expect(last.finishedAt != nil)
    }

    @Test func advanceSkipsEntriesWithoutAudioInACollection() async throws {
        let library = try Library(count: 3, inFolder: true)
        defer { library.cleanUp() }
        library.folder?.mergeContinuousPlayback(true, updatedAt: .now)
        AudioLibrary.removeAudio(from: library.entries[1])
        let session = library.session
        session.play(library.entries[0].id)
        try await settle(session)

        try await endCurrentItem(of: session)

        #expect(session.entryID == library.entries[2].id)
    }

    @Test func advanceUsesTheOrderAtTheMomentOfTheEnd() async throws {
        let library = try Library(count: 3, inFolder: true)
        defer { library.cleanUp() }
        library.folder?.mergeContinuousPlayback(true, updatedAt: .now)
        let session = library.session
        session.play(library.entries[0].id)
        try await settle(session)
        library.entries[2].sortOrder = 0
        library.entries[0].sortOrder = 1
        library.entries[1].sortOrder = 2

        try await endCurrentItem(of: session)

        #expect(session.entryID == library.entries[1].id)
    }

    @Test func lateEndOfThePreviousItemAfterAnAdvanceIsIgnored() async throws {
        let library = try Library(count: 3, inFolder: true)
        defer { library.cleanUp() }
        library.folder?.mergeContinuousPlayback(true, updatedAt: .now)
        let session = library.session
        session.play(library.entries[0].id)
        try await settle(session)
        let first = try #require(session.currentItem)
        try await endCurrentItem(of: session)
        #expect(session.entryID == library.entries[1].id)

        NotificationCenter.default.post(name: AVPlayerItem.didPlayToEndTimeNotification, object: first)
        try await Task.sleep(for: .milliseconds(100))

        #expect(session.entryID == library.entries[1].id)
        #expect(library.entries[1].finishedAt == nil)
        #expect(session.playWhenReady)
    }

    @Test func advanceSkipsAnEntryThatDoesNotLoadAndSaysSo() async throws {
        let library = try Library(count: 3, inFolder: true)
        defer { library.cleanUp() }
        library.folder?.mergeContinuousPlayback(true, updatedAt: .now)
        let broken = library.entries[1]
        try Data("not audio".utf8).write(to: try #require(broken.audioFileURL))
        let session = library.session
        session.play(library.entries[0].id)
        try await settle(session)

        try await endCurrentItem(of: session)
        for _ in 0..<200 where session.entryID != library.entries[2].id {
            try await Task.sleep(for: .milliseconds(20))
        }

        #expect(session.entryID == library.entries[2].id)
        #expect(session.playWhenReady)
        #expect(session.skippedTitle == broken.title)
        #expect(broken.finishedAt == nil)

        // The user moves on: the note goes.
        session.play(library.entries[0].id)
        #expect(session.skippedTitle == nil)
    }

    @Test func brokenLastEntryLeavesTheSessionAtTheEndOfTheLastOneThatPlayed() async throws {
        let library = try Library(count: 2, inFolder: true)
        defer { library.cleanUp() }
        library.folder?.mergeContinuousPlayback(true, updatedAt: .now)
        let (first, broken) = (library.entries[0], library.entries[1])
        try Data("not audio".utf8).write(to: try #require(broken.audioFileURL))
        let session = library.session
        session.play(first.id)
        try await settle(session)

        try await endCurrentItem(of: session)
        for _ in 0..<200 where session.entryID != first.id || session.duration == nil {
            try await Task.sleep(for: .milliseconds(20))
        }
        try await settle(session)

        #expect(session.entryID == first.id)
        #expect(session.state == .finished)
        #expect(!session.playWhenReady)
        #expect(abs(session.currentTime - 1) < Self.positionTolerance)
        #expect(session.skippedTitle == broken.title)
        #expect(first.finishedAt != nil)
        let relaunched = library.makeSession()
        relaunched.restoreLastEntry()
        #expect(relaunched.entryID == first.id)

        // Play starts the entry that ended over.
        session.play()
        #expect(abs(session.currentTime - 0) < Self.positionTolerance)
        #expect(session.playWhenReady)
    }

    @Test func playingAnEntryThatDoesNotLoadByHandFails() async throws {
        let library = try Library(count: 1, inFolder: true)
        defer { library.cleanUp() }
        library.folder?.mergeContinuousPlayback(true, updatedAt: .now)
        try Data("not audio".utf8).write(to: try #require(library.entries[0].audioFileURL))

        library.session.play(library.entries[0].id)
        for _ in 0..<200 where library.session.state == .preparing {
            try await Task.sleep(for: .milliseconds(20))
        }

        #expect(library.session.state == .failed(.unplayable))
        #expect(library.session.skippedTitle == nil)
    }

    @Test func playAfterTheEndStartsOver() async throws {
        let library = try Library(count: 1, inFolder: true)
        defer { library.cleanUp() }
        let session = library.session
        let entry = library.entries[0]
        session.play(entry.id)
        try await settle(session)
        try await endCurrentItem(of: session)
        #expect(session.state == .finished)

        session.play()

        #expect(session.state == .ready)
        #expect(session.playWhenReady)
        #expect(abs(session.currentTime - 0) < Self.positionTolerance)
        // Starting over does not unfinish it.
        #expect(entry.finishedAt != nil)
    }

    @Test func closingTheFinishedMiniPlayerEmptiesTheSession() async throws {
        let library = try Library(count: 1, inFolder: true)
        defer { library.cleanUp() }
        let session = library.session
        session.play(library.entries[0].id)
        try await settle(session)
        try await endCurrentItem(of: session)

        session.dismiss()

        #expect(session.state == .idle)
        #expect(!session.hasMiniPlayer)
    }

    @Test(arguments: [1.0, 0.6, 0.5])
    func savedPositionNearTheEndStartsOver(position: Double) async throws {
        let library = try Library(count: 1)
        defer { library.cleanUp() }
        let entry = library.entries[0]
        entry.lastPosition = position
        entry.lastPositionUpdatedAt = .now

        library.session.prepare(entry.id)
        for _ in 0..<100 where library.session.duration == nil {
            try await Task.sleep(for: .milliseconds(20))
        }

        // The audio lasts one second: from 0.5 on it is within half a second of the end.
        #expect(abs(library.session.currentTime - 0) < Self.positionTolerance)
        // Reading the position this way is not a move to save.
        library.session.savePosition()
        #expect(entry.lastPosition == position)
    }

    @Test func finishedEntryReplayedToTheMiddleResumesFromTheMiddle() async throws {
        let library = try Library(count: 1)
        defer { library.cleanUp() }
        let entry = library.entries[0]
        entry.mergeFinished(at: .now, updatedAt: .now)
        entry.lastPosition = 0.3
        entry.lastPositionUpdatedAt = .now

        library.session.prepare(entry.id)
        for _ in 0..<100 where library.session.duration == nil {
            try await Task.sleep(for: .milliseconds(20))
        }

        #expect(abs(library.session.currentTime - 0.3) < Self.positionTolerance)
        // Neither opening nor seeking unfinishes it.
        library.session.seek(to: 0.4)
        #expect(entry.finishedAt != nil)
    }

    @Test func changesWinOverADateFromAClockAheadOfThisOne() throws {
        let library = try Library(count: 1, inFolder: true)
        defer { library.cleanUp() }
        let entry = library.entries[0]
        let folder = try #require(library.folder)
        let ahead = Date.now.addingTimeInterval(3600)
        folder.mergeContinuousPlayback(true, updatedAt: ahead)
        entry.mergeFinished(at: ahead, updatedAt: ahead)

        folder.setContinuousPlayback(false)
        entry.markUnfinished()

        #expect(folder.continuousPlayback == false)
        #expect(folder.continuousPlaybackUpdatedAt == ahead.addingTimeInterval(0.001))
        #expect(entry.finishedAt == nil)
        #expect(entry.finishedUpdatedAt == ahead.addingTimeInterval(0.001))

        entry.markFinished()
        #expect(try #require(entry.finishedAt) > ahead.addingTimeInterval(0.001))
        #expect(entry.finishedUpdatedAt == entry.finishedAt)
    }

    @Test func markingAnEntryUnfinishedClearsItByDate() throws {
        let library = try Library(count: 1)
        defer { library.cleanUp() }
        let entry = library.entries[0]
        entry.mergeFinished(at: Date(timeIntervalSince1970: 100), updatedAt: Date(timeIntervalSince1970: 100))

        entry.mergeFinished(at: nil, updatedAt: .now)

        #expect(entry.finishedAt == nil)
        #expect(entry.finishedUpdatedAt != nil)
    }

    // MARK: Previous and next

    @Test(arguments: [true, false])
    func nextWhilePlayingPlaysTheNextEntry(continuousPlayback: Bool) async throws {
        let library = try Library(count: 3, inFolder: true)
        defer { library.cleanUp() }
        library.folder?.mergeContinuousPlayback(continuousPlayback, updatedAt: .now)
        let session = library.session
        session.play(library.entries[0].id)
        try await settle(session)

        session.next()

        #expect(session.entryID == library.entries[1].id)
        #expect(session.playWhenReady)
        #expect(session.hasMiniPlayer)
        #expect(library.entries[0].finishedAt == nil)
        #expect(library.entries[1].finishedAt == nil)
        // The entry that plays now is the one a relaunch brings back.
        let relaunched = library.makeSession()
        relaunched.restoreLastEntry()
        #expect(relaunched.entryID == library.entries[1].id)
    }

    @Test func nextOnAPauseLoadsTheNextEntryPaused() async throws {
        let library = try Library(count: 2, inFolder: true)
        defer { library.cleanUp() }
        let session = library.session
        session.play(library.entries[0].id)
        try await settle(session)
        session.pause()

        session.next()
        try await settle(session)

        #expect(session.entryID == library.entries[1].id)
        #expect(!session.playWhenReady)
        #expect(session.state == .ready)
        #expect(library.entries[0].finishedAt == nil)
    }

    @Test func nextOnAFinishedSessionLoadsTheNextEntryPaused() async throws {
        let library = try Library(count: 2, inFolder: true)
        defer { library.cleanUp() }
        library.folder?.setContinuousPlayback(false)
        let session = library.session
        session.play(library.entries[0].id)
        try await settle(session)
        try await endCurrentItem(of: session)
        #expect(session.state == .finished)

        session.next()
        try await settle(session)

        #expect(session.entryID == library.entries[1].id)
        #expect(!session.playWhenReady)
        #expect(session.state == .ready)
        #expect(library.entries[1].finishedAt == nil)
    }

    @Test(arguments: [true, false])
    func previousGoesToThePreviousEntryAndKeepsTheState(playing: Bool) async throws {
        let library = try Library(count: 3, inFolder: true)
        defer { library.cleanUp() }
        let session = library.session
        if playing {
            session.play(library.entries[1].id)
        } else {
            session.prepare(library.entries[1].id)
        }
        try await settle(session)

        session.previous()
        try await settle(session)

        #expect(session.entryID == library.entries[0].id)
        #expect(session.playWhenReady == playing)
        #expect(session.state == .ready)
        #expect(library.entries[1].finishedAt == nil)
        #expect(library.entries[0].finishedAt == nil)
    }

    @Test(arguments: [true, false])
    func previousInTheMiddleOfAnEntryMovesAndKeepsItsPosition(playing: Bool) async throws {
        let library = try Library(count: 2, inFolder: true, seconds: 8)
        defer { library.cleanUp() }
        let session = library.session
        let (first, second) = (library.entries[0], library.entries[1])
        if playing {
            session.play(second.id)
        } else {
            session.prepare(second.id)
        }
        try await settle(session)
        session.seek(to: 4)
        #expect(second.lastPosition == 4)

        session.previous()

        #expect(session.entryID == first.id)
        #expect(second.lastPosition == 4)
        #expect(second.finishedAt == nil)
        #expect(session.playWhenReady == playing)
    }

    @Test func previousStartsThePreviousEntryAtItsSavedPosition() async throws {
        let library = try Library(count: 2, inFolder: true, seconds: 8)
        defer { library.cleanUp() }
        let session = library.session
        session.play(library.entries[0].id)
        try await settle(session)
        session.seek(to: 3)
        session.next()
        try await settle(session)

        session.previous()
        try await settle(session)

        #expect(session.entryID == library.entries[0].id)
        #expect(abs(session.currentTime - 3) < Self.positionTolerance)
    }

    @Test(arguments: [true, false])
    func previousOnTheFirstEntryDoesNothing(playing: Bool) async throws {
        let library = try Library(count: 2, inFolder: true, seconds: 8)
        defer { library.cleanUp() }
        let session = library.session
        let first = library.entries[0]
        if playing {
            session.play(first.id)
        } else {
            session.prepare(first.id)
        }
        try await settle(session)
        session.seek(to: 4)
        let item = session.currentItem
        #expect(!session.hasNeighbour(.backward))
        #expect(!session.nowPlayingCanGoPrevious)

        session.previous()

        #expect(session.entryID == first.id)
        #expect(session.currentItem === item)
        #expect(abs(session.currentTime - 4) < Self.positionTolerance)
        #expect(first.lastPosition == 4)
        #expect(session.playWhenReady == playing)
    }

    @Test(arguments: [true, false])
    func anInterruptionPausesAndPlaybackResumesOnlyWhenTheSystemRecommendsIt(recommended: Bool) async throws {
        let library = try Library(count: 1)
        defer { library.cleanUp() }
        let session = library.session
        session.play(library.entries[0].id)
        try await settle(session)

        session.audioSession.interruptionBegan()
        #expect(!session.playWhenReady)
        session.audioSession.interruptionEnded(shouldResume: recommended)
        #expect(session.playWhenReady == recommended)

        // It was answered: another recommendation starts nothing.
        session.pause()
        session.audioSession.interruptionEnded(shouldResume: true)
        #expect(!session.playWhenReady)
    }

    @Test func pausedPlaybackDoesNotStartWhenAnInterruptionEnds() async throws {
        let library = try Library(count: 1)
        defer { library.cleanUp() }
        let session = library.session
        session.play(library.entries[0].id)
        try await settle(session)
        session.pause()
        session.audioSession.interruptionBegan()
        session.audioSession.interruptionEnded(shouldResume: true)
        #expect(!session.playWhenReady)

        // Nor when the user pauses during the interruption.
        session.play()
        session.audioSession.interruptionBegan()
        session.pause()
        session.audioSession.interruptionEnded(shouldResume: true)
        #expect(!session.playWhenReady)
    }

    @Test func aDismissedEntryDoesNotComeBackWhenAnInterruptionEnds() async throws {
        let library = try Library(count: 1)
        defer { library.cleanUp() }
        let session = library.session
        session.play(library.entries[0].id)
        try await settle(session)
        #expect(session.audioSessionHeld)

        session.audioSession.interruptionBegan()
        session.dismiss()
        session.audioSession.interruptionEnded(shouldResume: true)

        #expect(session.state == .idle)
        #expect(!session.playWhenReady)
        #expect(!session.audioSessionHeld)
    }

    @Test(arguments: [true, false])
    func anEntryThatCouldNotBeReadAfterASaveIsNotForgotten(playing: Bool) async throws {
        let library = try Library(count: 1, seconds: 8)
        defer { library.cleanUp() }
        let session = library.session
        let entry = library.entries[0]
        session.play(entry.id)
        try await settle(session)
        if !playing { session.pause() }

        session.willRead = { throw CocoaError(.fileReadUnknown) }
        entry.recordPosition(seconds: 5, duration: 8, words: { [] }, text: { entry.projection })
        try library.context.save()
        session.willRead = {}
        #expect(session.state == .idle)
        // Nothing counts from the old place, nor writes it.
        session.skip(by: 1)
        #expect(entry.lastPosition == 5)

        let relaunched = library.makeSession()
        relaunched.restoreLastEntry()
        #expect(relaunched.entryID == entry.id)

        session.play(entry.id)
        #expect(abs(session.currentTime - 5) < Self.positionTolerance)
        #expect(session.playWhenReady)
    }

    @Test func anEntryThatCannotBeReadAtLaunchIsStillTheLastOne() async throws {
        let library = try Library(count: 1)
        defer { library.cleanUp() }
        library.session.play(library.entries[0].id)
        try await settle(library.session)

        let unreadable = library.makeSession()
        unreadable.willRead = { throw CocoaError(.fileReadUnknown) }
        unreadable.restoreLastEntry()
        #expect(unreadable.entryID == nil)

        let next = library.makeSession()
        next.restoreLastEntry()
        #expect(next.entryID == library.entries[0].id)
    }

    @Test func theSystemShowsAnEntryFromItsFirstPlayUntilItIsDismissed() async throws {
        let library = try Library(count: 1)
        defer { library.cleanUp() }
        let session = library.session
        let surface = session.nowPlaying.surface
        session.prepare(library.entries[0].id)
        try await settle(session)
        #expect(surface.content == nil)

        session.play()
        #expect(surface.content?.id == library.entries[0].id.uuidString)
        #expect(surface.playbackSnapshot != nil)
        session.pause()
        #expect(surface.content != nil)

        session.dismiss()
        #expect(surface.content == nil)
        #expect(surface.playbackSnapshot == nil)
    }

    @Test func previousIsOfferedOnceAnEntryWithAudioAppearsBeforeTheFirst() async throws {
        let library = try Library(count: 2, inFolder: true)
        defer { library.cleanUp() }
        AudioLibrary.removeAudio(from: library.entries[0])
        let session = library.session
        session.play(library.entries[1].id)
        try await settle(session)
        #expect(!session.nowPlayingCanGoPrevious)

        try AudioLibrary.installTimed(
            library.silence(), as: library.newFile(), in: library.entries[0], hash: "h"
        ) { _ in }

        #expect(session.nowPlayingCanGoPrevious)
        #expect(session.playWhenReady)
    }

    @Test func nextOnTheLastEntryDoesNothing() async throws {
        let library = try Library(count: 2, inFolder: true)
        defer { library.cleanUp() }
        let session = library.session
        session.play(library.entries[0].id)
        try await settle(session)
        #expect(!session.hasNeighbour(.backward))
        #expect(session.hasNeighbour(.forward))

        session.next()
        try await settle(session)
        #expect(session.entryID == library.entries[1].id)
        #expect(!session.hasNeighbour(.forward))
        let item = session.currentItem

        session.next()
        #expect(session.entryID == library.entries[1].id)
        #expect(session.currentItem === item)
        #expect(session.playWhenReady)
    }

    @Test func nextAndPreviousSkipEntriesWithoutAudio() async throws {
        let library = try Library(count: 4, inFolder: true)
        defer { library.cleanUp() }
        AudioLibrary.removeAudio(from: library.entries[1])
        AudioLibrary.removeAudio(from: library.entries[2])
        let session = library.session
        session.play(library.entries[0].id)
        try await settle(session)

        session.next()
        #expect(session.entryID == library.entries[3].id)
        try await settle(session)

        session.previous()
        #expect(session.entryID == library.entries[0].id)
    }

    @Test func commandAvailabilityFollowsTheFolderWhilePlaying() async throws {
        let library = try Library(count: 3, inFolder: true)
        defer { library.cleanUp() }
        AudioLibrary.removeAudio(from: library.entries[1])
        AudioLibrary.removeAudio(from: library.entries[2])
        let session = library.session
        session.play(library.entries[0].id)
        try await settle(session)
        #expect(!session.nowPlayingCanGoNext)
        #expect(!session.nowPlayingCanGoPrevious)

        // Audio arrives for the next entry, with the session playing all the time.
        let file = library.newFile()
        try FileManager.default.moveItem(at: library.silence(), to: file)
        library.entries[1].audioFileName = file.lastPathComponent
        try library.entries[1].timeAudio()
        try library.context.save()
        #expect(session.nowPlayingCanGoNext)

        // The next entry is deleted.
        library.context.delete(library.entries[1])
        try library.context.save()
        #expect(!session.nowPlayingCanGoNext)
        #expect(session.playWhenReady)
    }

    @Test func commandAvailabilityFollowsAudioInstalledForAnotherEntry() async throws {
        let library = try Library(count: 2, inFolder: true)
        defer { library.cleanUp() }
        AudioLibrary.removeAudio(from: library.entries[1])
        let session = library.session
        session.play(library.entries[0].id)
        try await settle(session)
        #expect(!session.nowPlayingCanGoNext)

        try AudioLibrary.installTimed(
            library.silence(), as: library.newFile(), in: library.entries[1], hash: "h"
        ) { _ in }

        #expect(session.nowPlayingCanGoNext)
    }

    @Test(arguments: [true, false])
    func nextPassesOverAnEntryThatDoesNotLoad(playing: Bool) async throws {
        let library = try Library(count: 3, inFolder: true)
        defer { library.cleanUp() }
        let broken = library.entries[1]
        try Data("not audio".utf8).write(to: try #require(broken.audioFileURL))
        let session = library.session
        if playing {
            session.play(library.entries[0].id)
        } else {
            session.prepare(library.entries[0].id)
        }
        try await settle(session)

        session.next()
        try await settleMove(session)

        #expect(session.entryID == library.entries[2].id)
        #expect(session.state == .ready)
        #expect(session.playWhenReady == playing)
        #expect(session.skippedTitle == broken.title)
        #expect(session.hasMiniPlayer)
        #expect(broken.finishedAt == nil)
        #expect(library.entries[0].finishedAt == nil)
    }

    @Test(arguments: [true, false])
    func nextWithOnlyBrokenEntriesAheadStaysWhereItWas(playing: Bool) async throws {
        let library = try Library(count: 3, inFolder: true, seconds: 8)
        defer { library.cleanUp() }
        for broken in library.entries[1...] { try Data("not audio".utf8).write(to: try #require(broken.audioFileURL)) }
        let session = library.session
        let first = library.entries[0]
        if playing {
            session.play(first.id)
        } else {
            session.prepare(first.id)
        }
        try await settle(session)
        session.seek(to: 4)

        session.next()
        try await settleMove(session)

        #expect(session.entryID == first.id)
        #expect(session.state == .ready)
        #expect(session.playWhenReady == playing)
        #expect(abs(session.currentTime - 4) < Self.positionTolerance)
        #expect(first.lastPosition == 4)
        #expect(session.skippedTitle != nil)
        #expect(first.finishedAt == nil)
        #expect(session.hasMiniPlayer)
    }

    @Test(arguments: [true, false])
    func previousWithOnlyBrokenEntriesBehindStaysWhereItWas(playing: Bool) async throws {
        let library = try Library(count: 3, inFolder: true, seconds: 8)
        defer { library.cleanUp() }
        for broken in library.entries[..<2] { try Data("not audio".utf8).write(to: try #require(broken.audioFileURL)) }
        let session = library.session
        let last = library.entries[2]
        if playing {
            session.play(last.id)
        } else {
            session.prepare(last.id)
        }
        try await settle(session)
        session.seek(to: 5)

        session.previous()
        try await settleMove(session)

        #expect(session.entryID == last.id)
        #expect(session.state == .ready)
        #expect(session.playWhenReady == playing)
        #expect(abs(session.currentTime - 5) < Self.positionTolerance)
        #expect(session.skippedTitle != nil)
    }

    @Test func playingAnEntryThatDoesNotLoadStillFailsAfterMovesSkippedOne() async throws {
        let library = try Library(count: 3, inFolder: true)
        defer { library.cleanUp() }
        let broken = library.entries[1]
        try Data("not audio".utf8).write(to: try #require(broken.audioFileURL))
        let session = library.session
        session.play(library.entries[0].id)
        try await settle(session)
        session.next()
        try await settleMove(session)
        #expect(session.entryID == library.entries[2].id)

        session.play(broken.id)
        for _ in 0..<200 where session.state == .preparing { try await Task.sleep(for: .milliseconds(20)) }

        #expect(session.entryID == broken.id)
        #expect(session.state == .failed(.unplayable))
        #expect(!session.playWhenReady)
    }

    @Test func readerRegistrationAfterNextFromTheReaderKeepsTheSessionPlaying() async throws {
        let library = try Library(count: 2, inFolder: true)
        defer { library.cleanUp() }
        let session = library.session
        let (first, second) = (library.entries[0], library.entries[1])
        session.readerOpened(first.id)
        session.play(first.id)
        try await settle(session)

        // The reader moves to the new entry: the new one registers, the old one goes away.
        session.next()
        session.readerOpened(second.id)
        session.prepare(second.id)
        session.readerClosed(first.id)
        try await settle(session)

        #expect(session.entryID == second.id)
        #expect(session.state == .ready)
        #expect(session.playWhenReady)
        #expect(session.hasMiniPlayer)
    }

    @Test func nothingToMoveToWhenEveryNeighbourLacksAudio() async throws {
        let library = try Library(count: 2, inFolder: true)
        defer { library.cleanUp() }
        AudioLibrary.removeAudio(from: library.entries[1])
        let session = library.session
        session.play(library.entries[0].id)
        try await settle(session)

        session.next()

        #expect(!session.hasNeighbour(.forward))
        #expect(session.entryID == library.entries[0].id)
    }

    @Test func endOfThePreviousItemAfterNextIsIgnored() async throws {
        let library = try Library(count: 3, inFolder: true)
        defer { library.cleanUp() }
        library.folder?.mergeContinuousPlayback(true, updatedAt: .now)
        let session = library.session
        session.play(library.entries[0].id)
        try await settle(session)
        let first = try #require(session.currentItem)
        session.next()

        NotificationCenter.default.post(name: AVPlayerItem.didPlayToEndTimeNotification, object: first)
        try await Task.sleep(for: .milliseconds(100))

        #expect(session.entryID == library.entries[1].id)
        #expect(session.playWhenReady)
        #expect(library.entries[0].finishedAt == nil)
        #expect(library.entries[1].finishedAt == nil)
    }

    @Test func quickNextPressesEndOnTheRightEntry() async throws {
        let library = try Library(count: 5, inFolder: true)
        defer { library.cleanUp() }
        let session = library.session
        session.play(library.entries[0].id)

        session.next()
        session.next()
        session.next()

        #expect(session.entryID == library.entries[3].id)
        #expect(session.playWhenReady)
        try await settle(session)
        #expect(session.state == .ready)
        #expect(session.entryID == library.entries[3].id)

        session.previous()
        session.previous()
        #expect(session.entryID == library.entries[1].id)
    }

    @Test func seekingWhileTheLastPlayedEntryLoadsKeepsItFromFinishing() async throws {
        let library = try Library(count: 2, inFolder: true, seconds: 4)
        defer { library.cleanUp() }
        library.folder?.mergeContinuousPlayback(true, updatedAt: .now)
        let (first, broken) = (library.entries[0], library.entries[1])
        try Data("not audio".utf8).write(to: try #require(broken.audioFileURL))
        let session = library.session
        session.play(first.id)
        try await settle(session)
        try await endCurrentItem(of: session)
        try await wait { session.skippedTitle != nil && session.entryID == first.id }
        #expect(session.entryID == first.id)

        session.seek(to: 1)
        try await settle(session)

        #expect(session.state == .ready)
    }

    /// Sends the loaded item's end notification and lets the session handle it.
    private func endCurrentItem(of session: PlaybackSession) async throws {
        let item = try #require(session.currentItem)
        NotificationCenter.default.post(name: AVPlayerItem.didPlayToEndTimeNotification, object: item)
        try await Task.sleep(for: .milliseconds(100))
    }

    /// The playing test sessions run at a rate of 0.001, so a position drifts a little once the player reports it.
    private static let positionTolerance = 0.05

    /// Polls until `condition` holds. Fails the test, instead of carrying on, when it does not within `timeout`.
    private func wait(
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

    /// Waits until a Next or Previous has settled: nothing is preparing any more, and a skipped entry was noted.
    private func settleMove(_ session: PlaybackSession, sourceLocation: SourceLocation = #_sourceLocation) async throws
    {
        try await wait(sourceLocation: sourceLocation) {
            session.skippedTitle != nil && session.state != .preparing && session.duration != nil
        }
    }

    private func settle(_ session: PlaybackSession, sourceLocation: SourceLocation = #_sourceLocation) async throws {
        try await wait(sourceLocation: sourceLocation) { session.state != .preparing && session.duration != nil }
    }
}

/// Entries with a second of silence each.
@MainActor
private final class Library {
    let context: ModelContext
    let session: PlaybackSession
    /// Stands in for the app's local storage; one per library, so tests do not share a last entry.
    private let defaults = UserDefaults(suiteName: "koro-tests-\(UUID().uuidString)")!
    private(set) var entries: [Entry] = []
    private(set) var folder: Folder?
    private var files: [URL] = []

    /// - Parameter inFolder: the entries share a folder, in the order they were made.
    /// - Parameter seconds: the length of each entry's audio.
    init(count: Int, inFolder: Bool = false, seconds: Int = 1) throws {
        let container = try ModelContainer(
            for: Folder.self, Entry.self, Tombstone.self, Note.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        context = ModelContext(container)
        session = PlaybackSession(context: context, publishesNowPlaying: false, defaults: defaults)
        // The tests send the end themselves; a real second of silence must not end first.
        session.rate = 0.001
        if inFolder {
            let folder = Folder(name: "Folder")
            context.insert(folder)
            self.folder = folder
        }
        for index in 0..<count {
            let entry = Entry(title: "\(index)", body: "body", sortOrder: index, folder: folder)
            let file = newFile()
            try FileManager.default.moveItem(at: silence(seconds: seconds), to: file)
            entry.audioFileName = file.lastPathComponent
            try entry.timeAudio(duration: TimeInterval(seconds))
            context.insert(entry)
            entries.append(entry)
        }
        try context.save()
    }

    /// A session as after a relaunch: the same library and local storage, nothing loaded.
    func makeSession() -> PlaybackSession {
        PlaybackSession(context: context, publishesNowPlaying: false, defaults: defaults)
    }

    func newFile() -> URL {
        let url = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appending(path: "\(UUID().uuidString).caf")
        files.append(url)
        return url
    }

    func silence(seconds: Int = 1) throws -> URL {
        let url = URL.temporaryDirectory.appending(path: "\(UUID().uuidString).caf")
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 8000, channels: 1))
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(8000 * seconds)))
        buffer.frameLength = AVAudioFrameCount(8000 * seconds)
        try AVAudioFile(forWriting: url, settings: format.settings).write(from: buffer)
        return url
    }

    func cleanUp() {
        files.forEach { try? FileManager.default.removeItem(at: $0) }
    }
}
