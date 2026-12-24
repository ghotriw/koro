import AVFoundation
import BookImport
import Foundation
import SwiftData
import SwiftUI
import Testing

@testable import Koro
@testable import KoroLibrary

/// A book's one reading place (docs/books-plan.md, "A book's reading place"; decision 7 of
/// docs/books-continuous-reading.md): the model, its merge, playback moving it, progress and where Play starts.

private let words = ["one", "two", "three", "four"]

/// Gives the chapter four words, a tenth of a second each, as current timings of its audio. They end well before
/// the end of the audio, so no position here counts as having played through.
@MainActor
private func addTimings(to entry: Entry) throws {
    entry.body = words.joined(separator: " ")
    entry.audioHash = "audio-\(entry.id)"
    var location = 0
    var tokens: [WordToken] = []
    for (index, word) in words.enumerated() {
        tokens.append(
            WordToken(
                word: word, nsRange: NSRange(location: location, length: word.utf16.count),
                startTime: Double(index) * 0.1, endTime: Double(index + 1) * 0.1))
        location += word.utf16.count + 1
    }
    entry.setTimings(try JSONEncoder().encode(tokens), for: entry.projection)
    entry.recordBodyIdentity()
}

/// The offsets of the four words.
private let wordOffsets = [0, 4, 8, 14]

// MARK: - The value

@MainActor
@Suite struct ReadingPlaceModelTests {
    @Test func theSamePlaceAgainKeepsItsDateAndAnotherOneDatesAfterIt() throws {
        let library = try BookLibrary(chapters: [.audio, .audio])
        defer { library.cleanUp() }
        let (folder, entries) = (library.folder, library.entries)

        folder.setReadingPlace(chapter: entries[0], offset: 2, now: Date(timeIntervalSince1970: 100))
        folder.setReadingPlace(chapter: entries[0], offset: 2, now: Date(timeIntervalSince1970: 200))
        #expect(folder.readingPlace?.updatedAt == Date(timeIntervalSince1970: 100))

        // A clock behind the stored date still makes the change the newest.
        folder.setReadingPlace(chapter: entries[1], offset: 1, now: Date(timeIntervalSince1970: 50))
        let place = try #require(folder.readingPlace)
        #expect(place.entryID == entries[1].id)
        #expect(place.updatedAt > Date(timeIntervalSince1970: 100))
        #expect(place.identity == entries[1].textIdentity)
    }

    @Test func theOffsetIsKeptInsideTheChapterAndNeverPointsIntoAnAuxiliaryChapter() throws {
        let library = try BookLibrary(chapters: [.audio, .auxiliary])
        defer { library.cleanUp() }
        let (folder, entries) = (library.folder, library.entries)

        folder.setReadingPlace(chapter: entries[0], offset: 10_000)
        #expect(folder.readingPlace?.offset == entries[0].projection.text.utf16.count)
        folder.setReadingPlace(chapter: entries[0], offset: -5)
        #expect(folder.readingPlace?.offset == 0)

        let before = folder.readingPlace
        folder.setReadingPlace(chapter: entries[1], offset: 0)
        #expect(folder.readingPlace == before)
    }

    @Test func readingNeverWritesAChaptersOwnPosition() throws {
        let library = try BookLibrary(chapters: [.audio, .audio])
        defer { library.cleanUp() }
        let (folder, entries) = (library.folder, library.entries)
        let before = entries.map(\.position)

        folder.setReadingPlace(chapter: entries[0], offset: 3)
        folder.setReadingPlace(chapter: entries[1], offset: 2)

        #expect(entries.map(\.position) == before)
        #expect(entries.allSatisfy { $0.textOffset == nil })
    }

    @Test func aNewerPlaceIsTakenWholeAndAnOlderOneIsNot() throws {
        let library = try BookLibrary(chapters: [.audio, .audio])
        defer { library.cleanUp() }
        let (folder, entries) = (library.folder, library.entries)
        folder.setReadingPlace(chapter: entries[0], offset: 1, now: Date(timeIntervalSince1970: 100))
        let identity = entries[1].textIdentity

        let older = BookReadingPlace(
            entryID: entries[1].id, offset: 3, projectionVersion: identity.version, textHash: identity.hash,
            updatedAt: Date(timeIntervalSince1970: 50))
        #expect(!folder.mergeReadingPlace(older))
        #expect(folder.readingPlace?.entryID == entries[0].id)

        var newer = older
        newer.updatedAt = Date(timeIntervalSince1970: 150)
        #expect(folder.mergeReadingPlace(newer))
        #expect(folder.readingPlace == newer)
    }

    @Test func aPlaceOfAnotherTextIdentityOrOfAMissingOrAuxiliaryChapterIsNotTaken() throws {
        let library = try BookLibrary(chapters: [.audio, .audio, .auxiliary])
        defer { library.cleanUp() }
        let (folder, entries) = (library.folder, library.entries)
        folder.setReadingPlace(chapter: entries[0], offset: 1, now: Date(timeIntervalSince1970: 100))
        let local = folder.readingPlace
        let identity = entries[1].textIdentity
        let date = Date(timeIntervalSince1970: 500)

        let otherText = BookReadingPlace(
            entryID: entries[1].id, offset: 2, projectionVersion: identity.version, textHash: "another",
            updatedAt: date)
        let otherVersion = BookReadingPlace(
            entryID: entries[1].id, offset: 2, projectionVersion: identity.version + 1, textHash: identity.hash,
            updatedAt: date)
        let missing = BookReadingPlace(
            entryID: UUID(), offset: 2, projectionVersion: identity.version, textHash: identity.hash, updatedAt: date)
        let auxiliary = BookReadingPlace(
            entryID: entries[2].id, offset: 0, projectionVersion: entries[2].textIdentity.version,
            textHash: entries[2].textIdentity.hash, updatedAt: date)

        for place in [otherText, otherVersion, missing, auxiliary] {
            #expect(!folder.mergeReadingPlace(place))
        }
        #expect(!folder.mergeReadingPlace(nil))
        #expect(folder.readingPlace == local)
    }

    @Test func aPlaceReachesAnotherDeviceWithItsChapterAndIdentityNeverWithoutThem() throws {
        let source = try bookContext()
        let folder = Folder(name: "Book")
        folder.kind = .book
        let first = Entry(title: "One", body: "first chapter", sortOrder: 0, folder: folder)
        let second = Entry(title: "Two", body: "second chapter", sortOrder: 1, folder: folder)
        source.insert(folder)
        for entry in [first, second] {
            source.insert(entry)
            entry.recordBodyIdentity()
        }
        folder.setReadingPlace(chapter: second, offset: 4, now: Date(timeIntervalSince1970: 900))
        try source.save()

        let wire = try JSONEncoder().encode(try #require(SyncManifest.build(from: source)))
        let manifest = try JSONDecoder().decode(SyncManifest.self, from: wire)
        let target = try bookContext()
        let engine = SyncEngine(context: target)
        let peer = UUID()
        try engine.merge(published: manifest, by: peer)

        // The chapters are here but their text has not arrived: the place is not taken apart from them.
        let received = try #require(try target.fetch(FetchDescriptor<Folder>()).first)
        #expect(received.readingPlace == nil)

        for chapter in [first, second] {
            let url = URL.temporaryDirectory.appending(path: UUID().uuidString)
            try Data(chapter.body.utf8).write(to: url)
            try engine.receive(
                .text(chapter.id), at: url, from: peer)
        }
        try engine.merge(published: manifest, by: peer)

        #expect(received.readingPlace == folder.readingPlace)
        #expect(received.readingPlace?.entryID == second.id)
    }

    /// A book-kind folder of chapters, one per name, and a place in the second chapter.
    private func sourceBook(chapters names: [String], place offset: Int, identity: String? = nil) throws -> (
        ModelContext, Folder, [Entry]
    ) {
        let source = try bookContext()
        let folder = Folder(name: "Book")
        folder.kind = .book
        source.insert(folder)
        var chapters: [Entry] = []
        for index in names.indices {
            let entry = Entry(title: "Chapter \(index)", body: "text \(index)", sortOrder: index, folder: folder)
            // Markdown chapters: their text identity is that of their body, so it changes with the text.
            entry.recordBodyIdentity()
            source.insert(entry)
            chapters.append(entry)
        }
        folder.setReadingPlace(chapter: chapters[1], offset: offset, now: Date(timeIntervalSince1970: 900))
        if let identity { folder.readingTextHash = identity }
        try source.save()
        return (source, folder, chapters)
    }

    private func deliverBodies(of chapters: [Entry], to engine: SyncEngine, from peer: UUID) throws {
        for chapter in chapters {
            let url = URL.temporaryDirectory.appending(path: UUID().uuidString)
            try Data(chapter.body.utf8).write(to: url)
            try engine.receive(
                .text(chapter.id), at: url, from: peer)
        }
    }

    private func merge(_ source: ModelContext, into engine: SyncEngine, from peer: UUID) throws {
        let wire = try JSONEncoder().encode(try #require(SyncManifest.build(from: source)))
        let manifest = try JSONDecoder().decode(SyncManifest.self, from: wire)
        try engine.merge(published: manifest, by: peer)
    }

    @Test func aNewBookArrivesWithItsPlaceInTheSameSync() throws {
        let (source, folder, chapters) = try sourceBook(chapters: ["a", "b"], place: 5)
        let target = try bookContext()
        let engine = SyncEngine(context: target)
        let peer = UUID()

        try merge(source, into: engine, from: peer)
        try deliverBodies(of: chapters, to: engine, from: peer)

        let received = try #require(try target.fetch(FetchDescriptor<Folder>()).first)
        #expect(received.readingPlace == folder.readingPlace)
        #expect(received.readingPlace?.entryID == chapters[1].id)
    }

    @Test func aPlaceWaitsForAChapterWhoseTextIdentityChangesInTheSameSync() throws {
        let (source, folder, chapters) = try sourceBook(chapters: ["a", "b"], place: 5)
        let target = try bookContext()
        let engine = SyncEngine(context: target)
        let peer = UUID()
        try merge(source, into: engine, from: peer)
        try deliverBodies(of: chapters, to: engine, from: peer)
        let received = try #require(try target.fetch(FetchDescriptor<Folder>()).first)
        #expect(received.readingPlace == folder.readingPlace)

        // The chapter's text changes on the peer and the place is made in the new text.
        chapters[1].body = "changed text"
        chapters[1].bodyHash = "changed"
        chapters[1].recordBodyIdentity()
        chapters[1].markAsUpdated()
        folder.setReadingPlace(chapter: chapters[1], offset: 7, now: Date(timeIntervalSince1970: 2_000))
        try source.save()
        try merge(source, into: engine, from: peer)

        // The chapter is not applied yet, so the new place is not judged against its old identity.
        #expect(received.readingPlace?.offset == 5)
        try deliverBodies(of: [chapters[1]], to: engine, from: peer)

        #expect(received.readingPlace == folder.readingPlace)
        #expect(received.readingPlace?.offset == 7)
    }

    @Test func aPlaceOfAnotherTextIdentityThanTheChapterIsNotTakenInASync() throws {
        let (source, _, chapters) = try sourceBook(chapters: ["a", "b"], place: 5, identity: "somewhere else")
        let target = try bookContext()
        let engine = SyncEngine(context: target)
        let peer = UUID()

        try merge(source, into: engine, from: peer)
        try deliverBodies(of: chapters, to: engine, from: peer)
        try merge(source, into: engine, from: peer)

        let received = try #require(try target.fetch(FetchDescriptor<Folder>()).first)
        #expect(received.entries.count == 2)
        #expect(received.readingPlace == nil)
    }

    @Test func aPlaceSurvivesABackupRoundTripWhole() async throws {
        let source = try bookContext()
        let folder = Folder(name: "Book")
        folder.kind = .book
        let first = Entry(title: "One", body: "first chapter", sortOrder: 0, folder: folder)
        let second = Entry(title: "Two", body: "Вторая глава", sortOrder: 1, folder: folder)
        source.insert(folder)
        for entry in [first, second] {
            source.insert(entry)
            entry.recordBodyIdentity()
        }
        folder.setReadingPlace(chapter: second, offset: 7, now: Date(timeIntervalSince1970: 1_000))
        try source.save()

        let archive = try await BackupManager.shared.createBackup(modelContext: source)
        defer { try? FileManager.default.removeItem(at: archive) }
        let restored = try bookContext()
        try await BackupManager.shared.restoreBackup(from: archive, modelContext: restored)

        let restoredFolder = try #require(try restored.fetch(FetchDescriptor<Folder>()).first)
        #expect(restoredFolder.readingPlace == folder.readingPlace)
        #expect(restoredFolder.readingPlace?.offset == 7)
    }
}

// MARK: - Progress and resume

@MainActor
@Suite struct BookProgressFromTheReadingPlaceTests {
    private func book() throws -> (BookLibrary, Folder, [Entry]) {
        let library = try BookLibrary(chapters: [.audio, .audio, .audio])
        for entry in library.entries {
            entry.body = String(repeating: "x", count: 100)
            entry.recordBodyIdentity()
        }
        return (library, library.folder, library.entries)
    }

    @Test func progressIsZeroAtTheStartFollowsThePlaceBackAndForwardAndIsAllAtTheEnd() throws {
        let (library, folder, entries) = try book()
        defer { library.cleanUp() }

        #expect(folder.bookProgress == 0)

        folder.setReadingPlace(chapter: entries[1], offset: 50)
        #expect(folder.bookProgress == 0.5)

        folder.setReadingPlace(chapter: entries[2], offset: 100)
        #expect(folder.bookProgress == 1)

        // Back to the start of the book: 0 %, whatever was finished.
        entries[0].markFinished()
        folder.setReadingPlace(chapter: entries[0], offset: 0)
        #expect(folder.bookProgress == 0)
    }

    @Test func aChapterWhoseTextChangedCountsFromItsStartAndAGoneOneFromTheBooksStart() throws {
        let (library, folder, entries) = try book()
        defer { library.cleanUp() }
        folder.setReadingPlace(chapter: entries[1], offset: 80)

        entries[1].body = String(repeating: "y", count: 100)
        entries[1].recordBodyIdentity()
        #expect(folder.placeResolution == .chapterStart(entries[1].id))
        // The place is kept, not rewritten, and progress is the share of the chapters before it.
        #expect(folder.readingPlace?.offset == 80)
        #expect(abs(folder.bookProgress - 100.0 / 300.0) < 1e-9)

        folder.readingEntryID = UUID()
        #expect(folder.bookProgress == 0)
    }

    @Test func aCollectionKeepsProgressWeightedByItsEntriesOwnPositions() throws {
        let library = try BookLibrary(chapters: [.audio, .audio], kind: .collection)
        defer { library.cleanUp() }
        for entry in library.entries {
            entry.body = String(repeating: "x", count: 100)
            entry.recordBodyIdentity()
        }
        library.entries[0].recordReadingPlace(offset: 100)

        #expect(library.folder.bookProgress == 0.5)
    }
}

// MARK: - Playback moves the place

@MainActor
@Suite struct PlaybackMovesTheReadingPlaceTests {
    @Test func listeningMovesThePlaceToTheAudioPositionInTextAndPausingKeepsIt() async throws {
        let library = try BookLibrary(chapters: [.audio, .audio])
        defer { library.cleanUp() }
        let (session, folder, entries) = (library.session, library.folder, library.entries)
        try addTimings(to: entries[0])

        session.play(entries[0].id, at: 0.25)
        try await library.settle()
        #expect(folder.readingPlace?.entryID == entries[0].id)
        #expect(folder.readingPlace?.offset == wordOffsets[2])

        session.pause()
        let place = try #require(folder.readingPlace)
        // Playback went on a little while the test waited: the place is the word where it paused.
        #expect(wordOffsets[2...].contains(place.offset))
        // The chapter's own position is the audio's, in step with the place.
        #expect(entries[0].textOffset == place.offset)
        // The audio position in text is the place playback gave: a reader opened now follows.
        #expect(session.audioTextPlace == BookPlace(chapter: entries[0].id, offset: place.offset))
        #expect(
            PlaybackFollowing.opens(
                opensAt: BookPlace(chapter: place.entryID, offset: place.offset), audioPlace: session.audioTextPlace,
                sessionIsPlayed: session.hasMiniPlayer, atNamedPlace: false))
    }

    @Test func readingOnWhilePausedMakesTheReaderFreeAndPlayThereStartsAtTheShownPlace() async throws {
        let library = try BookLibrary(chapters: [.audio, .audio, .audio])
        defer { library.cleanUp() }
        let (session, folder, entries) = (library.session, library.folder, library.entries)
        try addTimings(to: entries[0])
        session.play(entries[0].id, at: 0.1)
        try await library.settle()
        session.pause()
        let paused = try #require(session.audioTextPlace)

        // Paused, so reading moves the place: to the end of the chapter.
        #expect(!session.intendsToPlay(in: folder))
        #expect(ReadingPlaceSaving.saves(.manualScroll, playbackHoldsBook: session.intendsToPlay(in: folder)))
        folder.setReadingPlace(chapter: entries[0], offset: entries[0].projection.text.utf16.count)
        let end = try #require(folder.readingPlace)
        #expect(folder.placeResolution == .place(chapter: entries[0].id, offset: end.offset))

        // Reopened, the place is not the audio position: free reading, even in the session's chapter.
        #expect(paused.offset != end.offset)
        #expect(
            !PlaybackFollowing.opens(
                opensAt: BookPlace(chapter: end.entryID, offset: end.offset), audioPlace: session.audioTextPlace,
                sessionIsPlayed: session.hasMiniPlayer, atNamedPlace: false))

        // Play in the free reader starts at the place shown: the word at the end, not the paused word.
        let playback = BookPlayback(session: session, following: false) { id in entries.first { $0.id == id } }
        playback.show(entries[0])
        playback.togglePlayback(startingAt: end.offset)
        #expect(session.playWhenReady)
        #expect(abs(session.currentTime - 0.3) < 0.05)
        #expect(playback.isFollowing)
    }

    @Test func playInAFollowingReaderContinuesTheSessionAtItsExactSeconds() async throws {
        let library = try BookLibrary(chapters: [.audio, .audio])
        defer { library.cleanUp() }
        let (session, entries) = (library.session, library.entries)
        try addTimings(to: entries[0])
        session.play(entries[0].id, at: 0.25)
        try await library.settle()
        session.pause()
        session.skip(by: 0.1)
        let seconds = session.currentTime

        let playback = BookPlayback(session: session, following: true) { id in entries.first { $0.id == id } }
        playback.show(entries[0])
        // The shown place is the first word, but the reader follows: it continues where the session is.
        playback.togglePlayback(startingAt: 0)

        #expect(session.playWhenReady)
        #expect(abs(session.currentTime - seconds) < 0.05)
    }

    @Test func choosingTheLastChapterPlaysItNotTheOneBefore() async throws {
        let library = try BookLibrary(chapters: [.audio, .audio, .audio])
        defer { library.cleanUp() }
        let (session, entries) = (library.session, library.entries)
        session.play(entries[1].id)
        session.pause()

        // The reader shows the short last chapter, chosen by hand, though the chapter before stays at the reading line.
        let playback = BookPlayback(session: session, following: false) { id in entries.first { $0.id == id } }
        playback.show(entries[2])
        playback.togglePlayback(startingAt: 0)

        #expect(session.entryID == entries[2].id)
        #expect(session.playWhenReady)
    }

    @Test func movingThePausedAudioMovesTheReadingPlace() async throws {
        let library = try BookLibrary(chapters: [.audio, .audio])
        defer { library.cleanUp() }
        let (session, folder, entries) = (library.session, library.folder, library.entries)
        try addTimings(to: entries[0])
        session.play(entries[0].id, at: 0.1)
        try await library.settle()
        session.pause()
        // Dragging the progress bar names a place itself: the scroll before it no longer counts.
        session.readOn(to: BookPlace(chapter: entries[1].id, offset: 2))

        session.seek(to: 0.3)
        try await Task.sleep(for: .milliseconds(500))

        #expect(session.entryID == entries[0].id)
        #expect(folder.readingPlace?.entryID == entries[0].id)
        #expect(folder.readingPlace?.offset == session.audioTextPlace?.offset)
    }

    /// A paused session on the second word of chapter 0; every chapter has timings.
    private func paused(_ library: BookLibrary) async throws {
        for entry in library.entries { try addTimings(to: entry) }
        library.session.play(library.entries[0].id, at: 0.15)
        try await library.settle()
        library.session.pause()
    }

    @Test func aScrollOnAPauseMovesTheWholeSessionOnceTheTextIsStill() async throws {
        let library = try BookLibrary(chapters: [.audio, .audio, .audio, .audio])
        defer { library.cleanUp() }
        let (session, folder, entries) = (library.session, library.folder, library.entries)
        try await paused(library)
        let generation = session.generation
        let moves = session.pausedMove.count
        let target = BookPlace(chapter: entries[2].id, offset: wordOffsets[2])

        for entry in entries { session.readOn(to: BookPlace(chapter: entry.id, offset: wordOffsets[3])) }
        session.readOn(to: target)
        #expect(session.entryID == entries[0].id)
        try await library.wait { session.entryID == target.chapter && session.duration != nil }

        // Only the last chapter was loaded.
        #expect(session.generation == generation + 1)
        #expect(session.currentEntry?.id == target.chapter)
        #expect(abs(session.currentTime - 0.2) < 0.01)
        #expect(session.audioTextPlace == target)
        #expect(session.hasMiniPlayer)
        #expect(!session.playWhenReady)
        #expect(session.nowPlayingCanSeek)
        #expect(folder.readingPlace?.entryID == target.chapter)
        #expect(folder.readingPlace?.offset == target.offset)
        // The text is there already and must not be moved.
        #expect(session.pausedMove.count == moves)
    }

    @Test func anotherScrollDropsThePlaceThatWasOnlyPassed() async throws {
        let library = try BookLibrary(chapters: [.audio, .audio])
        defer { library.cleanUp() }
        let session = library.session
        try await paused(library)
        let time = session.currentTime

        session.readOn(to: BookPlace(chapter: library.entries[1].id, offset: 0))
        session.cancelReading()
        try await Task.sleep(for: .milliseconds(500))

        #expect(session.entryID == library.entries[0].id)
        #expect(abs(session.currentTime - time) < 0.01)
    }

    @Test func readingWhileTheBookPlaysChangesNothing() async throws {
        let library = try BookLibrary(chapters: [.audio, .audio])
        defer { library.cleanUp() }
        let (session, entries) = (library.session, library.entries)
        session.play(entries[0].id)
        try await library.settle()

        session.readOn(to: BookPlace(chapter: entries[1].id, offset: 2))
        session.settleReading()
        session.choosePlace(BookPlace(chapter: entries[1].id, offset: 2))

        #expect(session.entryID == entries[0].id)
        #expect(session.playWhenReady)
        #expect(library.folder.readingPlace?.entryID == entries[0].id)
    }

    /// The controls that start from the place just scrolled to, before the text has been still long enough.
    enum Control: CaseIterable { case reader, system }

    @Test(arguments: Control.allCases, [0, 1])
    func playStartsAtTheSameSecondFromEveryControl(control: Control, chapter: Int) async throws {
        let library = try BookLibrary(chapters: [.audio, .audio])
        defer { library.cleanUp() }
        let (session, entries) = (library.session, library.entries)
        try await paused(library)
        let place = BookPlace(chapter: entries[chapter].id, offset: wordOffsets[3] + 1)
        let playback = BookPlayback(session: session, following: false) { id in entries.first { $0.id == id } }
        playback.show(entries[chapter])

        session.readOn(to: place)
        if control == .reader { playback.togglePlayback(startingAt: place.offset) } else { session.play() }

        #expect(session.playWhenReady)
        #expect(session.entryID == place.chapter)
        #expect(abs(session.currentTime - 0.3) < 0.01)
    }

    @Test(arguments: Control.allCases)
    func theWordOfThePauseKeepsItsExactSeconds(control: Control) async throws {
        let library = try BookLibrary(chapters: [.audio, .audio])
        defer { library.cleanUp() }
        let (session, entries) = (library.session, library.entries)
        try await paused(library)
        let spoken = try #require(session.audioTextPlace)
        let seconds = session.currentTime
        // Passed through another chapter without stopping there, back inside the word.
        session.readOn(to: BookPlace(chapter: entries[1].id, offset: 0))
        session.readOn(to: BookPlace(chapter: spoken.chapter, offset: spoken.offset + 1))
        session.settleReading()
        #expect(session.currentTime == seconds)

        let playback = BookPlayback(session: session, following: false) { id in entries.first { $0.id == id } }
        playback.show(entries[0])
        if control == .reader { playback.togglePlayback(startingAt: spoken.offset + 1) } else { session.play() }
        #expect(abs(session.currentTime - seconds) < 0.01)
    }

    @Test func aPausedArticleFollowsItsTextAndAnotherArticleLeavesItAlone() async throws {
        let library = try BookLibrary(chapters: [.audio, .audio], kind: .collection)
        defer { library.cleanUp() }
        let (session, entries) = (library.session, library.entries)
        try await paused(library)

        session.readOn(to: BookPlace(chapter: entries[1].id, offset: wordOffsets[3]))
        session.settleReading()
        #expect(session.entryID == entries[0].id)
        #expect(entries[1].readingPlace == wordOffsets[3])

        let place = BookPlace(chapter: entries[0].id, offset: wordOffsets[2])
        session.readOn(to: place)
        session.settleReading()
        #expect(session.audioTextPlace == place)

        let relaunched = PlaybackSession(
            context: library.context, publishesNowPlaying: false, defaults: library.defaults)
        relaunched.restoreLastEntry()
        #expect(relaunched.audioTextPlace == place)
    }

    @Test(arguments: [true, false])
    func readingAnotherBookLeavesTheSessionAloneAndPlayThereStartsAtItsPlace(playing: Bool) async throws {
        let library = try BookLibrary(chapters: [.audio, .audio])
        defer { library.cleanUp() }
        let session = library.session
        try await paused(library)
        if playing { session.play() }
        let other = Folder(name: "Other")
        other.kind = .book
        library.context.insert(other)
        let chapter = Entry(title: "Other", body: "", sortOrder: 0, folder: other)
        let file = library.newFile()
        try FileManager.default.moveItem(at: try TestAudio.silence(), to: file)
        chapter.audioFileName = file.lastPathComponent
        try chapter.timeAudio()
        library.context.insert(chapter)
        try addTimings(to: chapter)
        let playback = BookPlayback(session: session, following: false) { $0 == chapter.id ? chapter : nil }
        playback.show(chapter)
        let generation = session.generation

        session.readOn(to: BookPlace(chapter: chapter.id, offset: wordOffsets[2]))
        session.settleReading()

        #expect(session.generation == generation)
        #expect(session.entryID == library.entries[0].id)
        #expect(session.playWhenReady == playing)
        #expect(session.hasMiniPlayer)
        #expect(other.readingPlace?.offset == wordOffsets[2])
        // Its own controls show the place too.
        #expect(playback.player?.currentTime == entryTime(of: wordOffsets[2], in: chapter))

        playback.togglePlayback(startingAt: wordOffsets[2])
        #expect(session.entryID == chapter.id)
        #expect(session.playWhenReady)
        #expect(abs(session.currentTime - 0.2) < 0.01)
    }

    private func entryTime(of offset: Int, in entry: Entry) -> TimeInterval? {
        ReadingPosition.time(of: offset, in: entry.words)
    }

    @Test(arguments: [false, true])
    func readingWithoutPlayingMakesNoMiniPlayer(previewed: Bool) async throws {
        let library = try BookLibrary(chapters: [.audio, .audio])
        defer { library.cleanUp() }
        let (session, entries) = (library.session, library.entries)
        for entry in entries { try addTimings(to: entry) }
        let playback = BookPlayback(session: session, following: false) { id in entries.first { $0.id == id } }
        if previewed {
            playback.show(entries[0])
            playback.prepareCurrent(restorePosition: true)
            playback.show(entries[1])
        }

        session.readOn(to: BookPlace(chapter: entries[1].id, offset: wordOffsets[1]))
        session.settleReading()

        #expect(!session.hasMiniPlayer)
        #expect(session.entryID == (previewed ? entries[1].id : nil))
        #expect(library.folder.readingPlace?.entryID == entries[1].id)
        #expect(library.defaults.string(forKey: PlaybackSession.lastEntryKey) == nil)
        playback.close()
        #expect(session.state == .idle)
    }

    /// The seconds always follow the text, so looking into another chapter never costs the place in this one.
    @Test func lookingIntoAnotherChapterAndBackKeepsThePlaceInALongChapter() async throws {
        let library = try BookLibrary(chapters: [.audio, .audio])
        defer { library.cleanUp() }
        let (session, folder, entries) = (library.session, library.folder, library.entries)
        session.play(entries[0].id, at: 0.6)
        try await library.settle()
        session.pause()

        session.readOn(to: BookPlace(chapter: entries[1].id, offset: 6))
        session.settleReading()
        #expect(session.entryID == entries[1].id)
        #expect(session.currentTime == 0.25)
        #expect(entries[0].lastPosition.map { abs($0 - 0.6) < 0.05 } == true)

        session.readOn(to: BookPlace(chapter: entries[0].id, offset: 11))
        session.settleReading()
        #expect(session.entryID == entries[0].id)
        #expect(session.currentTime == 0.5)
        #expect(entries[0].lastPosition == 0.5)
        #expect(folder.readingPlace?.offset == 11)
    }

    @Test func aPauseReadOnIntoASpokenChapterMakesNothingUntilPlay() async throws {
        let library = try BookLibrary(chapters: [.audio, .silent], speech: true)
        let (session, entries) = (library.session, library.entries)
        defer {
            session.shutDown()
            library.cleanUp()
        }
        try addTimings(to: entries[0])
        session.play(entries[0].id, at: 0.15)
        try await library.settle()
        session.pause()

        session.readOn(to: BookPlace(chapter: entries[1].id, offset: 11))
        session.settleReading()
        #expect(session.entryID == entries[1].id)
        #expect(session.hasMiniPlayer)
        #expect(session.liveSpeech == nil)
        #expect(session.queue.work.isIdle)

        // The place outlives a relaunch, without a file too.
        let relaunched = PlaybackSession(
            context: library.context, publishesNowPlaying: false, defaults: library.defaults)
        relaunched.restoreLastEntry()
        #expect(relaunched.audioTextPlace == BookPlace(chapter: entries[1].id, offset: 11))
        #expect(relaunched.hasMiniPlayer)

        session.play()
        #expect(session.liveSpeech?.offset == 11)
    }

    @Test func newAudioOfThePausedChapterKeepsThePlaceReadTo() async throws {
        let library = try BookLibrary(chapters: [.audio, .silent])
        defer { library.cleanUp() }
        let (session, entry) = (library.session, library.entries[1])
        session.play(library.entries[0].id)
        session.pause()
        session.readOn(to: BookPlace(chapter: entry.id, offset: 11))
        session.settleReading()

        try library.installAudio(in: entry, words: TestAudio.evenWords(of: entry.projection.text, duration: 1))

        #expect(session.audioTextPlace == BookPlace(chapter: entry.id, offset: 11))
        #expect(!session.playWhenReady)
    }

    @Test func aNewerPlaceFromAnotherDeviceMovesThePausedSessionButTheEndOfAChapterDoesNot() async throws {
        let library = try BookLibrary(chapters: [.audio, .audio, .audio])
        defer { library.cleanUp() }
        let (session, folder, entries) = (library.session, library.folder, library.entries)
        try await paused(library)
        func arrive(_ entry: Entry, _ offset: Int, after seconds: TimeInterval) throws {
            let identity = entry.textIdentity
            #expect(
                folder.mergeReadingPlace(
                    BookReadingPlace(
                        entryID: entry.id, offset: offset, projectionVersion: identity.version,
                        textHash: identity.hash, updatedAt: Date(timeIntervalSinceNow: seconds))))
            try library.context.save()
        }
        let moves = session.pausedMove.count

        try arrive(entries[2], wordOffsets[1], after: 60)
        #expect(session.audioTextPlace == BookPlace(chapter: entries[2].id, offset: wordOffsets[1]))
        #expect(!session.playWhenReady)
        // An open reader goes there.
        #expect(session.pausedMove.count == moves + 1)

        try arrive(entries[1], entries[1].projection.text.utf16.count, after: 120)
        #expect(session.entryID == entries[2].id)
    }

    /// It was read there, not here: only the sync of the folder's own date may move the book in the library.
    @Test func aPlaceFromAnotherDeviceIsNoActivityHere() async throws {
        let library = try BookLibrary(chapters: [.audio, .audio])
        defer { library.cleanUp() }
        let (session, folder, entries) = (library.session, library.folder, library.entries)
        try await paused(library)
        let active = folder.lastActivityAt

        for (index, entry) in entries.enumerated() {
            let identity = entry.textIdentity
            folder.mergeReadingPlace(
                BookReadingPlace(
                    entryID: entry.id, offset: wordOffsets[3], projectionVersion: identity.version,
                    textHash: identity.hash, updatedAt: Date(timeIntervalSinceNow: Double(index + 1) * 60)))
            try library.context.save()
            #expect(session.audioTextPlace == BookPlace(chapter: entry.id, offset: wordOffsets[3]))
            session.sceneDidChange(to: .background)
            #expect(folder.lastActivityAt == active)
        }
    }

    /// The reader carries the place it shows over an edit, made here or on another device.
    @Test(arguments: [true, false])
    func aPlaceCarriedOverAnEditIsSavedButIsNoActivity(isHeld: Bool) async throws {
        let library = try BookLibrary(chapters: [.audio, .audio], kind: .collection)
        defer { library.cleanUp() }
        let (session, folder) = (library.session, library.folder)
        try await paused(library)
        let entry = library.entries[isHeld ? 0 : 1]
        let place = BookPlace(chapter: entry.id, offset: wordOffsets[2])
        let active = folder.lastActivityAt

        session.carryReading(to: place)
        session.sceneDidChange(to: .background)
        #expect(entry.textOffset == place.offset)
        #expect(folder.lastActivityAt == active)

        session.readOn(to: BookPlace(chapter: entry.id, offset: wordOffsets[1]))
        session.settleReading()
        #expect(folder.lastActivityAt > active)
    }

    @Test func aPlaceFromAnotherDeviceTakesTheOpenTextThere() async throws {
        let library = try BookLibrary(chapters: [.audio, .audio, .silent])
        defer { library.cleanUp() }
        let (session, folder, entries) = (library.session, library.folder, library.entries)
        session.play(entries[0].id, at: 0.4)
        try await library.settle()
        session.pause()
        let playback = BookPlayback(session: session, following: false) { id in entries.first { $0.id == id } }
        playback.show(entries[0])
        let map = try BookText(
            chapters: entries.map {
                BookChapter(
                    entryID: $0.id,
                    content: .init(
                        identity: $0.textIdentity, projection: $0.projection, imagePlacements: [], blockStyles: []))
            }
        ).map
        // The chapter shown already, another one with a file and one without.
        for (index, entry) in entries.enumerated() {
            let count = session.pausedMove.count
            let identity = entry.textIdentity
            folder.mergeReadingPlace(
                BookReadingPlace(
                    entryID: entry.id, offset: 11, projectionVersion: identity.version, textHash: identity.hash,
                    updatedAt: Date(timeIntervalSinceNow: Double(index + 1) * 60)))
            try library.context.save()
            playback.refreshSpoken()

            #expect(session.entryID == entry.id)
            #expect(session.pausedMove.count > count)
            // The spoken word where there is a file, the place itself in a chapter without audio.
            #expect(
                playback.target(of: session.pausedMove, in: map)
                    == map.bookRange(
                        chapter: entry.id, range: NSRange(location: 11, length: entry.audioHash == nil ? 1 : 5)))
        }
    }

    /// The player reports a time from before the seek, or one rounded to just before the word: neither may take the
    /// paused session back.
    @Test(arguments: [(0, 2), (0, 3), (1, 3)])
    func thePausedAudioStaysOnTheWordReadToWhateverThePlayerReports(chapter: Int, word: Int) async throws {
        let library = try BookLibrary(chapters: [.audio, .audio])
        defer { library.cleanUp() }
        let (session, entries) = (library.session, library.entries)
        try await paused(library)
        let place = BookPlace(chapter: entries[chapter].id, offset: wordOffsets[word])

        session.readOn(to: place)
        session.settleReading()
        try await library.settle()
        try await Task.sleep(for: .milliseconds(500))

        #expect(session.audioTextPlace == place)
    }

    @Test func nextAndPreviousCountFromTheChapterJustScrolledToBeforeItLoads() async throws {
        let library = try BookLibrary(chapters: [.audio, .audio, .audio])
        defer { library.cleanUp() }
        let (session, entries) = (library.session, library.entries)
        try await paused(library)
        #expect(!session.nowPlayingCanGoPrevious)

        session.readOn(to: BookPlace(chapter: entries[1].id, offset: 0))
        #expect(session.entryID == entries[0].id)
        for direction in [PlaybackDirection.forward, .backward] {
            #expect(session.canMove(direction, from: entries[1].id))
        }
        #expect(session.nowPlayingCanGoPrevious)
        #expect(session.requestMove(.forward))
        #expect(session.entryID == entries[2].id)

        // The last chapter has no next one, and a dropped scroll gives the answer back to the held chapter.
        session.choosePlace(BookPlace(chapter: entries[0].id, offset: 0))
        session.readOn(to: BookPlace(chapter: entries[2].id, offset: 0))
        #expect(!session.nowPlayingCanGoNext)
        session.cancelReading()
        #expect(session.nowPlayingCanGoNext)
        #expect(!session.canMove(.forward, from: entries[2].id))
    }

    @Test func nextAsksBeforeLeavingTheMiddleOfAChapterThatIsStillLoading() async throws {
        let library = try BookLibrary(chapters: [.audio, .audio, .audio])
        defer { library.cleanUp() }
        let (session, entries) = (library.session, library.entries)
        try await paused(library)

        session.readOn(to: BookPlace(chapter: entries[1].id, offset: wordOffsets[2]))
        #expect(!session.requestMove(.forward))

        #expect(session.duration == nil)
        #expect(session.entryID == entries[1].id)
        #expect(session.pendingMove == .init(direction: .forward, chapter: entries[1].id))
    }

    @Test(arguments: [1, 3])
    func aPositionArrivingWhileTheUserReadsOnDoesNotWin(word: Int) async throws {
        let offset = wordOffsets[word]
        let library = try BookLibrary(chapters: [.audio], kind: .collection)
        defer { library.cleanUp() }
        let (session, entry) = (library.session, library.entries[0])
        try await paused(library)
        let moves = session.pausedMove.count
        let place = BookPlace(chapter: entry.id, offset: offset)

        session.readOn(to: place)
        entry.recordPosition(seconds: 0.25, duration: 1)
        try library.context.save()
        session.settleReading()
        try library.context.save()

        #expect(session.audioTextPlace == place)
        #expect(entry.readingPlace == offset)
        #expect(session.pausedMove.count == moves)
    }

    @Test func closingTheMiniPlayerLeavesAnOpenReaderWithoutAudioAlone() throws {
        let library = try BookLibrary(chapters: [.audio, .silent], kind: .collection)
        defer { library.cleanUp() }
        let (session, entries) = (library.session, library.entries)
        session.play(entries[0].id)
        session.readerOpened(entries[1].id)

        session.dismiss()

        #expect(session.state == .idle)
        #expect(session.waitingStatus == nil)
    }

    @Test func anEditCarriesThePlaceOfAChapterWithoutAudioWithItsText() throws {
        let library = try BookLibrary(chapters: [.audio, .silent])
        defer { library.cleanUp() }
        let (session, entry) = (library.session, library.entries[1])
        session.play(library.entries[0].id)
        session.pause()
        session.readOn(to: BookPlace(chapter: entry.id, offset: 6))
        session.settleReading()

        entry.replaceBody("New: " + entry.body)
        try library.context.save()

        #expect(session.audioTextPlace == BookPlace(chapter: entry.id, offset: 11))
        #expect(entry.readingPlace == 11)
        #expect(library.folder.placeResolution == .place(chapter: entry.id, offset: 11))
    }

    @Test func movingThePausedAudioIsAnnouncedToReadersAndPlayingItIsNot() async throws {
        let library = try BookLibrary(chapters: [.audio, .audio])
        defer { library.cleanUp() }
        let session = library.session
        session.play(library.entries[0].id)
        try await library.settle()
        session.skip(by: 0.1)
        #expect(session.pausedMove.count == 0)
        session.pause()

        session.skip(by: 0.1)
        #expect(session.pausedMove.count == 1)
        session.next()
        #expect(session.pausedMove.count == 2)
    }

    @Test func closingTheMiniPlayerGivesThePlayerToTheOpenReader() throws {
        let library = try BookLibrary(chapters: [.audio, .audio], kind: .collection)
        defer { library.cleanUp() }
        let (session, entries) = (library.session, library.entries)
        session.play(entries[0].id)
        session.readerOpened(entries[1].id)

        session.dismiss()

        #expect(session.entryID == entries[1].id)
        #expect(!session.playWhenReady)
        #expect(!session.hasMiniPlayer)
    }

    @Test func savingAPausedStreamKeepsThePlaceReadOnTo() async throws {
        let library = try BookLibrary(chapters: [.silent], speech: true)
        let (session, entry) = (library.session, library.entries[0])
        defer {
            session.shutDown()
            library.cleanUp()
        }
        session.play(entry.id, fromTextOffset: 0)
        session.pause()
        session.readOn(to: BookPlace(chapter: entry.id, offset: 7))
        session.settleReading()

        session.savePosition()

        // "beta", the word at the place.
        #expect(entry.readingPlace == 6)
        #expect(session.liveSpeech?.offset == 6)
        #expect(session.liveSpeech?.activeRange == NSRange(location: 6, length: 4))
    }

    @Test func aSkipInAPreviewCountsFromThePlaceReadTo() async throws {
        let library = try BookLibrary(chapters: [.audio], kind: .collection)
        defer { library.cleanUp() }
        let (session, entry) = (library.session, library.entries[0])
        try addTimings(to: entry)
        let reader = PlaybackViewModel(entry: entry)
        reader.attach(to: session, restorePosition: true)
        let time = try #require(ReadingPosition.time(of: wordOffsets[2], in: entry.words))

        session.readOn(to: BookPlace(chapter: entry.id, offset: wordOffsets[2]))
        reader.skip(by: 0.1)
        #expect(abs(session.currentTime - time - 0.1) < 0.01)
        // The next skip goes on from the audio.
        reader.skip(by: 0.1)
        #expect(abs(session.currentTime - time - 0.2) < 0.01)
        #expect(!session.hasMiniPlayer)
    }

    @Test func theChapterShownAgainGetsThePlayerWhenTheMiniPlayerCloses() throws {
        let library = try BookLibrary(chapters: [.audio, .audio, .audio])
        defer { library.cleanUp() }
        let (session, entries) = (library.session, library.entries)
        session.play(entries[2].id)
        let playback = BookPlayback(session: session, following: false) { id in entries.first { $0.id == id } }
        playback.show(entries[0])
        playback.show(entries[1])
        playback.show(entries[0])

        session.dismiss()

        #expect(session.entryID == entries[0].id)
    }

    @Test func movingToAChapterWhilePausedMovesTheReadingPlaceToItsStart() async throws {
        let library = try BookLibrary(chapters: [.audio, .audio, .audio, .audio])
        defer { library.cleanUp() }
        let (session, folder, entries) = (library.session, library.folder, library.entries)
        session.play(entries[0].id)
        session.pause()
        session.readOn(to: BookPlace(chapter: entries[1].id, offset: 0))

        // From the chapter read on to, not the one paused.
        session.next()

        #expect(session.entryID == entries[2].id)
        #expect(!session.playWhenReady)
        #expect(folder.readingPlace?.entryID == entries[2].id)
        #expect(folder.readingPlace?.offset == 0)
    }

    @Test(arguments: [true, false])
    func closingTheMiniPlayerSavesThePositionAndEndsTheSession(playing: Bool) async throws {
        let library = try BookLibrary(chapters: [.audio, .audio])
        defer { library.cleanUp() }
        let (session, folder, entries) = (library.session, library.folder, library.entries)
        try addTimings(to: entries[0])
        session.play(entries[0].id, at: 0.25)
        try await library.settle()
        if !playing { session.pause() }

        session.dismiss()

        #expect(session.state == .idle)
        #expect(!session.playWhenReady)
        #expect(!session.hasMiniPlayer)
        #expect(try #require(entries[0].lastPosition) >= 0.25)
        #expect(folder.readingPlace?.entryID == entries[0].id)
    }

    @Test func waitingForAChaptersAudioHoldsThePlaceLikePlaying() throws {
        let library = try BookLibrary(chapters: [.audio, .silent])
        defer { library.cleanUp() }
        let (session, folder, entries) = (library.session, library.folder, library.entries)

        session.play(entries[1].id)

        #expect(session.state == .waiting)
        #expect(session.intendsToPlay(in: folder))
        #expect(!ReadingPlaceSaving.saves(.manualScroll, playbackHoldsBook: session.intendsToPlay(in: folder)))
        #expect(folder.readingPlace?.entryID == entries[1].id)
    }

    @Test func thePlaceOfAnotherFolderPlayingIsNotHeld() throws {
        let library = try BookLibrary(chapters: [.audio, .audio])
        defer { library.cleanUp() }
        let podcast = Folder(name: "Podcast")
        library.context.insert(podcast)
        let episode = Entry(title: "Episode", body: "body", folder: podcast)
        let file = library.newFile()
        try FileManager.default.moveItem(at: try TestAudio.silence(), to: file)
        episode.audioFileName = file.lastPathComponent
        try episode.timeAudio()
        library.context.insert(episode)
        try library.context.save()

        library.session.play(episode.id)

        #expect(library.session.playWhenReady)
        #expect(!library.session.intendsToPlay(in: library.folder))
        #expect(library.folder.readingPlace == nil)
    }

    @Test func thePlaceGoesToTheEndWhenTheLastPrimaryChapterPlaysThrough() async throws {
        let library = try BookLibrary(chapters: [.audio, .audio, .auxiliary])
        defer { library.cleanUp() }
        let (session, folder, entries) = (library.session, library.folder, library.entries)
        for entry in entries {
            entry.recordBodyIdentity()
        }
        session.play(entries[1].id)
        let item = try #require(session.currentItem)

        NotificationCenter.default.post(name: AVPlayerItem.didPlayToEndTimeNotification, object: item)
        try await library.wait { session.state == .finished || session.entryID != entries[1].id }

        let place = try #require(folder.readingPlace)
        #expect(place.entryID == entries[1].id)
        #expect(place.offset == entries[1].projection.text.utf16.count)
        #expect(folder.bookProgress == 1)
    }

    @Test func aBooksLastEntryIsNotRecordedAndACollectionsStillIs() throws {
        let book = try BookLibrary(chapters: [.audio, .audio])
        defer { book.cleanUp() }
        book.session.play(book.entries[1].id)
        #expect(book.folder.lastEntryID == nil)

        let collection = try BookLibrary(chapters: [.audio, .audio], kind: .collection)
        defer { collection.cleanUp() }
        collection.session.play(collection.entries[1].id)
        #expect(collection.folder.lastEntryID == collection.entries[1].id)
        #expect(collection.folder.readingPlace == nil)
    }
}

// MARK: - Entry points

@Test func onlyANamedPlaceCarriesARange() {
    let range = NSRange(location: 3, length: 1)
    #expect(BookEntryPoint.place(range).namedRange == range)
    #expect(BookEntryPoint.resume.namedRange == nil)
    #expect(BookEntryPoint.chapterStart.namedRange == nil)
    #expect(BookEntryPoint.session.namedRange == nil)
}
