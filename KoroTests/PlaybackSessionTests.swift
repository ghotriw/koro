import AVFoundation
import Foundation
import SwiftData
import Testing

@testable import Koro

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

    /// Another window must not change what the system's Play button starts.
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
        noted.tokens = try JSONEncoder().encode([
            WordToken(word: "body", nsRange: NSRange(location: 0, length: 4), startTime: 0.5, endTime: 0.9)
        ])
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
        #expect(session.currentTime == 0.5)
    }

    /// Closing the other window hands the player to the note's reader, which must still be at the note.
    @Test func noteSurvivesTheOtherReaderClosing() throws {
        let library = try Library(count: 2)
        defer { library.cleanUp() }
        let session = library.session
        let (listened, noted) = (library.entries[0], library.entries[1])
        noted.lastPosition = 0.2
        noted.tokens = try JSONEncoder().encode([
            WordToken(word: "body", nsRange: NSRange(location: 0, length: 4), startTime: 0.5, endTime: 0.9)
        ])
        session.readerOpened(listened.id)
        session.play(listened.id)
        let reader = PlaybackViewModel(entry: noted)
        reader.attach(to: session, restorePosition: false)
        reader.show(NSRange(location: 0, length: 4))

        session.readerClosed(listened.id)

        #expect(session.entryID == noted.id)
        #expect(!session.playWhenReady)
        #expect(reader.currentTime == 0.5)
        #expect(reader.activeRange == NSRange(location: 0, length: 4))

        reader.togglePlayback()

        #expect(session.playWhenReady)
        #expect(session.currentTime == 0.5)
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
        #expect(session.currentTime == 0.7)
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

        #expect(session.currentTime == 1)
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

    @Test func lastReaderLeavingStopsPlayback() throws {
        let library = try Library(count: 1)
        defer { library.cleanUp() }
        let session = library.session
        let id = library.entries[0].id
        session.readerOpened(id)
        session.readerOpened(id)
        session.play(id, at: 0.5)

        session.readerClosed(id)
        #expect(session.playWhenReady)
        session.readerClosed(id)

        #expect(session.state == .idle)
        #expect(session.entryID == nil)
        #expect(library.entries[0].lastPosition == 0.5)
    }

    @Test func newAudioKeepsThePauseAndRemovedAudioFails() throws {
        let library = try Library(count: 1)
        defer { library.cleanUp() }
        let session = library.session
        let entry = library.entries[0]
        session.prepare(entry.id)
        session.seek(to: 0.5)
        let previous = try #require(session.currentItem)

        try AudioLibrary.install(
            library.silence(), as: try #require(entry.audioFileURL), in: entry, tokens: nil, hash: "new"
        ) { _ in }

        #expect(session.currentItem !== previous)
        #expect(session.currentTime == 0)
        #expect(!session.playWhenReady)

        session.play()
        AudioLibrary.removeAudio(from: entry)

        #expect(session.state == .failed(.removed))
        #expect(!session.playWhenReady)
    }

    /// A restore installs audio together with the position measured in it.
    @Test func newAudioStartsAtThePositionInstalledWithIt() throws {
        let library = try Library(count: 1)
        defer { library.cleanUp() }
        let session = library.session
        let entry = library.entries[0]
        session.prepare(entry.id)

        try AudioLibrary.install(
            library.silence(), as: library.newFile(), in: entry, tokens: nil, hash: "new"
        ) { $0.lastPosition = 0.5 }
        session.savePosition()

        #expect(session.currentTime == 0.5)
        #expect(entry.lastPosition == 0.5)
    }

    @Test func audioArrivingInAnOpenReaderIsLoadedPaused() throws {
        let library = try Library(count: 1)
        defer { library.cleanUp() }
        let session = library.session
        let entry = Entry(title: "No audio", body: "body")
        library.context.insert(entry)
        session.readerOpened(entry.id)

        try AudioLibrary.install(
            library.silence(), as: library.newFile(), in: entry, tokens: nil, hash: "new"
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

        DeletionService.delete(library.entries[0], in: library.context)
        try library.context.save()

        #expect(library.session.state == .idle)
        #expect(library.session.entryID == nil)
    }

    private func settle(_ session: PlaybackSession) async throws {
        for _ in 0..<100 where session.state == .preparing {
            try await Task.sleep(for: .milliseconds(20))
        }
    }
}

/// Entries with a second of silence each.
@MainActor
private final class Library {
    let context: ModelContext
    let session: PlaybackSession
    private(set) var entries: [Entry] = []
    private var files: [URL] = []

    init(count: Int) throws {
        let container = try ModelContainer(
            for: Folder.self, Entry.self, Tombstone.self, Note.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        context = ModelContext(container)
        session = PlaybackSession(context: context, publishesNowPlaying: false)
        for index in 0..<count {
            let entry = Entry(title: "\(index)", body: "body")
            let file = newFile()
            try FileManager.default.moveItem(at: silence(), to: file)
            entry.audioFileURL = file
            context.insert(entry)
            entries.append(entry)
        }
        try context.save()
    }

    func newFile() -> URL {
        let url = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appending(path: "\(UUID().uuidString).caf")
        files.append(url)
        return url
    }

    func silence() throws -> URL {
        let url = URL.temporaryDirectory.appending(path: "\(UUID().uuidString).caf")
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 8000, channels: 1))
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 8000))
        buffer.frameLength = 8000
        try AVAudioFile(forWriting: url, settings: format.settings).write(from: buffer)
        return url
    }

    func cleanUp() {
        files.forEach { try? FileManager.default.removeItem(at: $0) }
    }
}
