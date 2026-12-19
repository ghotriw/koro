import AVFoundation
import BookImport
import Foundation
import SwiftData
import Testing

@testable import Koro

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
        let peer = UUID()
        SyncEngine.merge(remote: manifest, remotePeerUUID: peer, context: target, manager: P2PManager.shared)

        // The chapters are here but their text has not arrived: the place is not taken apart from them.
        let received = try #require(try target.fetch(FetchDescriptor<Folder>()).first)
        #expect(received.readingPlace == nil)

        for chapter in [first, second] {
            let url = URL.temporaryDirectory.appending(path: UUID().uuidString)
            try Data(chapter.body.utf8).write(to: url)
            SyncEngine.handleReceivedResource(
                name: "body:\(chapter.id.uuidString)", at: url, fromPeerUUID: peer, context: target,
                manager: P2PManager.shared)
        }
        SyncEngine.merge(remote: manifest, remotePeerUUID: peer, context: target, manager: P2PManager.shared)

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

    private func deliverBodies(of chapters: [Entry], to target: ModelContext, from peer: UUID) throws {
        for chapter in chapters {
            let url = URL.temporaryDirectory.appending(path: UUID().uuidString)
            try Data(chapter.body.utf8).write(to: url)
            SyncEngine.handleReceivedResource(
                name: "body:\(chapter.id.uuidString)", at: url, fromPeerUUID: peer, context: target,
                manager: P2PManager.shared)
        }
    }

    private func merge(_ source: ModelContext, into target: ModelContext, from peer: UUID) throws {
        let wire = try JSONEncoder().encode(try #require(SyncManifest.build(from: source)))
        let manifest = try JSONDecoder().decode(SyncManifest.self, from: wire)
        SyncEngine.merge(remote: manifest, remotePeerUUID: peer, context: target, manager: P2PManager.shared)
    }

    @Test func aNewBookArrivesWithItsPlaceInTheSameSync() throws {
        let (source, folder, chapters) = try sourceBook(chapters: ["a", "b"], place: 5)
        let target = try bookContext()
        let peer = UUID()

        try merge(source, into: target, from: peer)
        try deliverBodies(of: chapters, to: target, from: peer)

        let received = try #require(try target.fetch(FetchDescriptor<Folder>()).first)
        #expect(received.readingPlace == folder.readingPlace)
        #expect(received.readingPlace?.entryID == chapters[1].id)
    }

    @Test func aPlaceWaitsForAChapterWhoseTextIdentityChangesInTheSameSync() throws {
        let (source, folder, chapters) = try sourceBook(chapters: ["a", "b"], place: 5)
        let target = try bookContext()
        let peer = UUID()
        try merge(source, into: target, from: peer)
        try deliverBodies(of: chapters, to: target, from: peer)
        let received = try #require(try target.fetch(FetchDescriptor<Folder>()).first)
        #expect(received.readingPlace == folder.readingPlace)

        // The chapter's text changes on the peer and the place is made in the new text.
        chapters[1].body = "changed text"
        chapters[1].bodyHash = "changed"
        chapters[1].recordBodyIdentity()
        chapters[1].markAsUpdated()
        folder.setReadingPlace(chapter: chapters[1], offset: 7, now: Date(timeIntervalSince1970: 2_000))
        try source.save()
        try merge(source, into: target, from: peer)

        // The chapter is not applied yet, so the new place is not judged against its old identity.
        #expect(received.readingPlace?.offset == 5)
        try deliverBodies(of: [chapters[1]], to: target, from: peer)

        #expect(received.readingPlace == folder.readingPlace)
        #expect(received.readingPlace?.offset == 7)
    }

    @Test func aPlaceOfAnotherTextIdentityThanTheChapterIsNotTakenInASync() throws {
        let (source, _, chapters) = try sourceBook(chapters: ["a", "b"], place: 5, identity: "somewhere else")
        let target = try bookContext()
        let peer = UUID()

        try merge(source, into: target, from: peer)
        try deliverBodies(of: chapters, to: target, from: peer)
        try merge(source, into: target, from: peer)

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

    @Test func aChapterWithoutTimingsSetsItsStartWhenPlaybackEntersItAndSavesDoNotMoveIt() async throws {
        let library = try BookLibrary(chapters: [.audio, .audio])
        defer { library.cleanUp() }
        let (session, folder, entries) = (library.session, library.folder, library.entries)
        folder.setReadingPlace(chapter: entries[1], offset: 3)

        session.play(entries[1].id)
        #expect(folder.readingPlace?.entryID == entries[1].id)
        #expect(folder.readingPlace?.offset == 0)

        // Without current timings the audio has no word to give: the place stays where reading put it.
        folder.setReadingPlace(chapter: entries[1], offset: 2)
        session.seek(to: 0.5)
        session.pause()
        #expect(folder.readingPlace?.offset == 2)
        #expect(session.audioTextPlace == BookPlace(chapter: entries[1].id, offset: 0))
    }

    @Test func aSaveWhilePausedLeavesThePlaceToTheReader() async throws {
        let library = try BookLibrary(chapters: [.audio, .audio])
        defer { library.cleanUp() }
        let (session, folder, entries) = (library.session, library.folder, library.entries)
        try addTimings(to: entries[0])
        session.play(entries[0].id, at: 0.1)
        try await library.settle()
        session.pause()
        folder.setReadingPlace(chapter: entries[1], offset: 2)
        let place = folder.readingPlace

        session.seek(to: 0.3)

        #expect(folder.readingPlace == place)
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
        try FileManager.default.moveItem(at: try BookLibrary.silence(), to: file)
        episode.audioFileURL = file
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
