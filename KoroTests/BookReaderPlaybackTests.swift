import BookImport
import Foundation
import SwiftData
import Testing

@testable import Koro

// Playback in the continuous reader (docs/books-continuous-reading.md, step 4, decisions 6 and 8).

private func para(_ text: String) -> Block { Block(content: .paragraph(inlines: [.text(TextRun(text))])) }

/// A book of `count` text chapters, "Chapter 0" and on.
private func makeBook(count: Int) throws -> (ids: [UUID], map: BookTextMap) {
    let ids = (0..<count).map { _ in UUID() }
    let chapters = try ids.enumerated().map { index, id in
        let document = ChapterDocument(blocks: [para("Chapter \(index) says words to listen to.")])
        let projection = try document.projection()
        return BookChapter(
            entryID: id,
            content: .init(
                identity: projection.identity, projection: projection,
                imagePlacements: document.imagePlacements(in: projection),
                blockStyles: ReaderBlockStyle.make(document: document, projection: projection)))
    }
    return (ids, try BookText(chapters: chapters).map)
}

// MARK: - Highlight and following

@MainActor
@Suite struct BookReaderFollowingTests {
    @Test func theWordOfChapterTenIsHighlightedButMovesNoReaderOpenedAtChapterThreeFromTheContents() throws {
        let (ids, map) = try makeBook(count: 12)
        let word = NSRange(location: 10, length: 5)

        // The reader opened at chapter 3 by a choice of the user while chapter 10 plays.
        let following = PlaybackFollowing.opens(
            opensAt: BookPlace(chapter: ids[3], offset: 0), audioPlace: BookPlace(chapter: ids[10], offset: 10),
            sessionIsPlayed: true, atNamedPlace: false)
        let highlight = map.bookRange(chapter: ids[10], range: word)

        #expect(!following)
        #expect(highlight != nil)
        #expect(highlight.map { map.chapterID(atCharacter: $0.location) } == ids[10])
        // The highlight alone gives no scroll target; the place the reader opens at is chapter 3's.
        #expect(ScrollTarget.choose(navigation: nil, place: nil, word: highlight, following: following) == nil)
    }

    @Test func aFollowingReaderFollowsTheWordAfterTheAutomaticAdvanceAndAFreeOneDoesNot() throws {
        let (ids, map) = try makeBook(count: 6)
        let word = try #require(map.bookRange(chapter: ids[4], range: NSRange(location: 0, length: 7)))

        // Following: chapter 4 becomes current and the word is the scroll target.
        #expect(
            CurrentChapter.afterSessionMoved(to: ids[4], following: true, current: ids[3], chapters: ids) == ids[4])
        #expect(
            ScrollTarget.choose(navigation: nil, place: nil, word: word, following: true) == .word(word))

        // Free: the chapter on screen stays current and the word moves nothing.
        #expect(
            CurrentChapter.afterSessionMoved(to: ids[4], following: false, current: ids[3], chapters: ids) == ids[3])
        #expect(ScrollTarget.choose(navigation: nil, place: nil, word: word, following: false) == nil)
    }

    @Test func aSessionChapterOutsideTheFlowDoesNotChangeTheCurrentChapter() throws {
        let (ids, _) = try makeBook(count: 3)
        #expect(
            CurrentChapter.afterSessionMoved(to: UUID(), following: true, current: ids[1], chapters: ids) == ids[1])
        #expect(CurrentChapter.afterSessionMoved(to: nil, following: true, current: ids[1], chapters: ids) == ids[1])
    }

    @Test(arguments: [
        // (event, state before, state after)
        (PlaybackFollowing.Event.pressedPlay, false, true),
        (.tappedWord, false, true),
        (.wentBack, false, true),
        (.movedPlayer, false, true),
        (.chosePlace, true, false),
        // A scroll that hides the word frees the reader; one that leaves it keeps the state either way.
        (.scrollStopped(wordOnScreen: false, playing: true), true, false),
        (.scrollStopped(wordOnScreen: true, playing: true), true, true),
        (.scrollStopped(wordOnScreen: true, playing: true), false, false),
        // Without a word there is nothing to lose.
        (.scrollStopped(wordOnScreen: nil, playing: true), true, true),
        (.scrollStopped(wordOnScreen: nil, playing: true), false, false),
        // Paused or stopped, a manual scroll makes the reader free even with the word on screen.
        (.scrollStopped(wordOnScreen: true, playing: false), true, false),
        (.scrollStopped(wordOnScreen: nil, playing: false), true, false),
        (.scrollStopped(wordOnScreen: true, playing: false), false, false),
    ])
    func followingChangesOnlyByDecisionEight(event: PlaybackFollowing.Event, before: Bool, after: Bool) {
        #expect(PlaybackFollowing.after(event, following: before) == after)
    }

    @Test(arguments: [
        // (same chapter, same offset, the session is played, a named place, follows)
        (true, true, true, false, true),
        (false, true, true, false, false),
        // The session's chapter, but another place in it: free reading.
        (true, false, true, false, false),
        (true, true, false, false, false),
        (true, true, true, true, false),
    ])
    func theReaderOpensFollowingOnlyWhereTheReadingPlaceIsTheAudioPosition(
        sameChapter: Bool, sameOffset: Bool, played: Bool, named: Bool, follows: Bool
    ) {
        let chapter = UUID()
        let audio = BookPlace(chapter: chapter, offset: 40)
        let opening = BookPlace(chapter: sameChapter ? chapter : UUID(), offset: sameOffset ? 40 : 41)
        #expect(
            PlaybackFollowing.opens(
                opensAt: opening, audioPlace: audio, sessionIsPlayed: played, atNamedPlace: named) == follows)
        #expect(
            !PlaybackFollowing.opens(opensAt: opening, audioPlace: nil, sessionIsPlayed: true, atNamedPlace: false))
    }

    @Test(arguments: [
        // (current is the session's, the session is played, following, control)
        (false, true, false, PlaybackReturn.miniPlayer),
        (false, true, true, .miniPlayer),
        (true, true, false, .backButton),
        (true, true, true, .nothing),
        (true, false, false, .nothing),
        (false, false, false, .nothing),
    ])
    func theWayBackToPlaybackFollowsTheTable(
        isSession: Bool, played: Bool, following: Bool, control: PlaybackReturn
    ) {
        #expect(
            PlaybackReturn.control(currentIsSessionChapter: isSession, sessionIsPlayed: played, following: following)
                == control)
    }

    @Test func theMiniPlayerOfAChapterOfTheSameBookScrollsTheReaderAndOpensNoNewScreen() throws {
        let (ids, _) = try makeBook(count: 4)
        #expect(PlaybackReturn.tap(sessionChapter: ids[2], inChaptersOfThisBook: ids) == .scrollThisReader)
        #expect(PlaybackReturn.tap(sessionChapter: UUID(), inChaptersOfThisBook: ids) == .openReader)
    }

    @Test(arguments: [
        // (first visible character, end of the last visible line, word, visible)
        (0, 99, NSRange(location: 90, length: 5), true),
        // The middle of the bottom line is on screen, though the line starts before the word.
        (0, 99, NSRange(location: 95, length: 4), true),
        // The next line is not.
        (0, 99, NSRange(location: 100, length: 4), false),
        (50, 99, NSRange(location: 40, length: 5), false),
        // A word that starts above and reaches into the view is partly visible.
        (50, 99, NSRange(location: 45, length: 8), true),
    ])
    func aWordIsVisibleWhenItTouchesTheLinesOnScreen(first: Int, last: Int, word: NSRange, visible: Bool) {
        #expect(TranscriptTextView.isVisible(word: word, first: first, last: last) == visible)
    }

    @Test func aKeyThatScrollsNothingReportsNoStoppedScroll() {
        let origin = CGPoint(x: 0, y: 120)
        #expect(!TranscriptTextView.scrolled(from: origin, to: origin))
        #expect(TranscriptTextView.scrolled(from: origin, to: CGPoint(x: 0, y: 480)))
        // A live scroll that began before a baseline was taken reports as before.
        #expect(TranscriptTextView.scrolled(from: nil, to: origin))
    }

    @Test func aChapterWithAudioOpensAtItsPlaceOfListeningAndANamedPlaceStillWins() throws {
        let (ids, map) = try makeBook(count: 4)
        let listening = NSRange(location: 14, length: 5)
        let start = try #require(map.bookRange(of: ids[2])).location

        #expect(
            BookOpening.offset(chapter: ids[2], startRange: nil, listening: listening, savedPlace: nil, in: map)
                == start + 14)
        #expect(
            BookOpening.offset(
                chapter: ids[2], startRange: NSRange(location: 3, length: 2), listening: listening, savedPlace: nil,
                in: map) == start + 3)
        // Nothing heard yet: the start of the chapter.
        #expect(
            BookOpening.offset(chapter: ids[2], startRange: nil, listening: nil, savedPlace: nil, in: map) == start)
    }
}

// MARK: - The session

@MainActor
@Suite struct BookReaderPlaybackTests {
    private func playback(_ library: BookLibrary, following: Bool = false) -> BookPlayback {
        let entries = library.entries
        return BookPlayback(session: library.session, following: following) { id in entries.first { $0.id == id } }
    }

    @Test func scrollingPastChaptersWithAudioPreparesNone() throws {
        let library = try BookLibrary(chapters: [.audio, .audio, .audio, .audio])
        defer { library.cleanUp() }
        let session = library.session
        let playback = playback(library)

        // Opening at chapter 0 loads it, paused.
        playback.show(library.entries[0])
        playback.prepareCurrent(restorePosition: true)
        #expect(session.entryID == library.entries[0].id)

        // Scrolling on makes 1, 2 and 3 current one after the other. The prepared preview of 0 stays loaded and
        // nothing else is loaded.
        for entry in library.entries.dropFirst() { playback.show(entry) }

        #expect(session.entryID == library.entries[0].id)
        #expect(session.state != .idle)

        // Closing the reader lets every chapter it opened go at once.
        let ids = Set(library.entries.map(\.id))
        #expect(!ids.isDisjoint(with: session.readers))
        playback.close()
        #expect(ids.isDisjoint(with: session.readers))
        #expect(session.entryID == nil)
    }

    @Test func aCuedPlaceSurvivesScrollingIntoAnotherChapterAndBack() throws {
        let library = try BookLibrary(chapters: [.audio, .audio])
        defer { library.cleanUp() }
        let session = library.session
        let playback = playback(library)
        playback.show(library.entries[0])
        session.cue(library.entries[0].id, at: 0.5)

        playback.show(library.entries[1])
        playback.show(library.entries[0])

        #expect(session.cuedTime(for: library.entries[0].id) == 0.5)
        // Opened once however often it is shown.
        #expect(session.readers.filter { $0 == library.entries[0].id }.count == 1)
    }

    @Test func scrollingPastChaptersLeavesWhatIsPlayingAlone() async throws {
        let library = try BookLibrary(chapters: [.audio, .audio, .audio])
        defer { library.cleanUp() }
        let session = library.session
        let playback = playback(library)
        session.play(library.entries[0].id)
        let generation = session.generation

        playback.show(library.entries[1])
        playback.show(library.entries[2])

        #expect(session.entryID == library.entries[0].id)
        #expect(session.playWhenReady)
        #expect(session.generation == generation)
    }

    @Test func playingChapterThreeFromTheContentsToItsEndMakesChapterFourCurrent() async throws {
        let library = try BookLibrary(chapters: [.audio, .audio, .audio, .audio, .audio])
        defer { library.cleanUp() }
        let session = library.session
        let playback = playback(library)
        let order = library.entries.map(\.id)
        var current = library.entries[3]
        // The reader opened at chapter 3 from the contents: free, and chapter 3 is current.
        playback.show(current)
        #expect(!playback.isFollowing)

        playback.togglePlayback()
        #expect(playback.isFollowing)
        #expect(session.entryID == current.id)

        try await library.endCurrentItem()

        #expect(session.entryID == library.entries[4].id)
        let next = CurrentChapter.afterSessionMoved(
            to: session.entryID, following: playback.isFollowing, current: current.id, chapters: order)
        #expect(next == library.entries[4].id)
        current = library.entries[4]
        playback.show(current)
        // The spoken chapter is the current one, so one model serves both.
        #expect(playback.spoken === playback.player)
    }

    @Test func aFreeReaderStaysOnItsChapterWhenPlaybackMovesOn() async throws {
        let library = try BookLibrary(chapters: [.audio, .audio, .audio])
        defer { library.cleanUp() }
        let session = library.session
        let playback = playback(library)
        playback.show(library.entries[0])
        session.play(library.entries[0].id)
        playback.apply(.scrollStopped(wordOnScreen: false, playing: session.playWhenReady))
        #expect(!playback.isFollowing)

        try await library.endCurrentItem()
        playback.refreshSpoken()

        #expect(session.entryID == library.entries[1].id)
        #expect(
            CurrentChapter.afterSessionMoved(
                to: session.entryID, following: playback.isFollowing, current: library.entries[0].id,
                chapters: library.entries.map(\.id)) == library.entries[0].id)
        // The word of the session's chapter is still read, from a model of its own.
        #expect(playback.spoken?.entryID == library.entries[1].id)
        #expect(playback.spoken !== playback.player)
    }

    @Test func goingBackToPlaybackWhilePausedFollowsAndLeavesThePlayerAlone() async throws {
        let library = try BookLibrary(chapters: [.audio, .audio, .audio])
        defer { library.cleanUp() }
        let session = library.session
        let playback = playback(library)
        playback.show(library.entries[0])
        session.play(library.entries[0].id)
        try await library.settle()
        session.pause()
        session.skip(by: 0.2)
        let time = session.currentTime

        // The user scrolls so that the word leaves the screen, then goes back.
        playback.apply(.scrollStopped(wordOnScreen: false, playing: session.playWhenReady))
        #expect(!playback.isFollowing)
        #expect(
            PlaybackReturn.control(
                currentIsSessionChapter: session.entryID == library.entries[0].id,
                sessionIsPlayed: session.hasMiniPlayer,
                following: playback.isFollowing) == .backButton)
        playback.apply(.wentBack)

        #expect(playback.isFollowing)
        #expect(session.entryID == library.entries[0].id)
        #expect(!session.playWhenReady)
        #expect(session.currentTime == time)
        #expect(session.state == .ready)
    }
}

// MARK: - With the timings of the test book

#if DEBUG
    @MainActor
    @Suite struct BookReaderTimingsTests {
        private func importBook(_ library: ImportedLibrary) async throws -> (folder: Folder, chapters: [Entry]) {
            let folder = try await DebugTestBook.importWithAudio(
                from: TestBookFixtureTests.fixture, into: library.context, storage: library.storage)
            return (folder, BookTextBuilder.readingOrder(of: folder))
        }

        private func removeAudio(of folder: Folder) {
            for entry in folder.entries {
                if let url = entry.audioFileURL { try? FileManager.default.removeItem(at: AudioLibrary.file(of: url)) }
            }
        }

        private func makeSession(_ library: ImportedLibrary) -> PlaybackSession {
            let session = PlaybackSession(
                context: library.context, publishesNowPlaying: false,
                defaults: UserDefaults(suiteName: "koro-reader-\(UUID().uuidString)")!)
            session.rate = 0.01
            return session
        }

        @Test func aTapOnAWordPlaysItsChapterFromThatWordAndFollows() async throws {
            let library = try ImportedLibrary()
            defer { library.cleanUp() }
            let (folder, chapters) = try await importBook(library)
            defer { removeAudio(of: folder) }
            let session = makeSession(library)
            let playback = BookPlayback(session: session, following: false) { id in chapters.first { $0.id == id } }
            playback.show(chapters[0])
            let target = chapters[1]
            let token = try #require(target.words.dropFirst(3).first)

            let played = playback.tapWord(in: target, range: token.nsRange)

            #expect(played)
            #expect(session.entryID == target.id)
            #expect(session.playWhenReady)
            #expect(abs(session.currentTime - token.startTime) < 0.01)
            #expect(playback.isFollowing)
        }

        @Test func aTapWithoutAFileStartsSpeechOnlyForBookAudio() async throws {
            let library = try ImportedLibrary()
            defer { library.cleanUp() }
            let (folder, chapters) = try await importBook(library)
            defer { removeAudio(of: folder) }
            let session = makeSession(library)
            let playback = BookPlayback(session: session, following: false) { id in chapters.first { $0.id == id } }
            let silent = try #require(chapters.last)
            #expect(silent.audioFileURL == nil)

            defer { session.shutDown() }
            let word = NSRange(location: 0, length: 4)
            silent.setAudioSource(.userFile)
            #expect(!playback.tapWord(in: silent, range: word))
            #expect(session.entryID == nil)
            #expect(!playback.isFollowing)

            silent.setAudioSource(.book)
            #expect(playback.tapWord(in: silent, range: word))
            #expect(session.entryID == silent.id)
            #expect(session.liveSpeech?.offset == 0)
            #expect(playback.isFollowing)
        }

        @Test func theListeningPlaceAndTheReturnTargetAreTheWordOfTheSavedPosition() async throws {
            let library = try ImportedLibrary()
            defer { library.cleanUp() }
            let (folder, chapters) = try await importBook(library)
            defer { removeAudio(of: folder) }
            let session = makeSession(library)
            let playback = BookPlayback(session: session, following: false) { id in chapters.first { $0.id == id } }
            let entry = chapters[1]
            let token = try #require(entry.words.dropFirst(2).first)
            entry.recordPosition(seconds: token.startTime + 0.01, duration: nil)

            // Before the session loads anything: the chapter opens where it was listened to.
            playback.show(entry)
            #expect(playback.listeningPlace == token.nsRange)

            let book = try await BookTextBuilder.bookText(for: folder)
            session.play(entry.id, at: token.startTime + 0.01)
            session.pause()
            #expect(
                playback.returnTarget(in: book.map) == book.map.bookRange(chapter: entry.id, range: token.nsRange))
            #expect(!session.playWhenReady)
        }

        @Test(arguments: [PlaybackDirection.forward, .backward])
        func previousAndNextInThePlayerFollowAndScrollToTheWordOfTheNewChapter(direction: PlaybackDirection)
            async throws
        {
            let library = try ImportedLibrary()
            defer { library.cleanUp() }
            let (folder, chapters) = try await importBook(library)
            defer { removeAudio(of: folder) }
            let session = makeSession(library)
            let playback = BookPlayback(session: session, following: false) { id in chapters.first { $0.id == id } }
            let from = direction == .forward ? chapters[0] : chapters[1]
            let to = direction == .forward ? chapters[1] : chapters[0]
            playback.show(from)
            session.play(from.id)
            playback.apply(.scrollStopped(wordOnScreen: false, playing: session.playWhenReady))
            #expect(!playback.isFollowing)
            let book = try await BookTextBuilder.bookText(for: folder)

            playback.move(direction)

            #expect(playback.isFollowing)
            #expect(session.entryID == to.id)
            #expect(
                CurrentChapter.afterSessionMoved(
                    to: session.entryID, following: playback.isFollowing, current: from.id,
                    chapters: chapters.map(\.id)) == to.id)
            let target = try #require(playback.returnTarget(in: book.map))
            #expect(book.map.chapterID(atCharacter: target.location) == to.id)
        }

        @Test(arguments: ["playing", "paused", "not loaded"])
        func choosingAPlaceInAChapterWithAudioLeavesTheAudioWhereItWas(state: String) async throws {
            let library = try ImportedLibrary()
            defer { library.cleanUp() }
            let (folder, chapters) = try await importBook(library)
            defer { removeAudio(of: folder) }
            let session = makeSession(library)
            let playback = BookPlayback(session: session, following: true) { id in chapters.first { $0.id == id } }
            let entry = chapters[1]
            let heard = try #require(entry.words.dropFirst(2).first)
            entry.recordPosition(seconds: heard.startTime + 0.01, duration: nil)
            playback.show(entry)
            if state != "not loaded" {
                session.play(entry.id)
                try await Task.sleep(for: .milliseconds(300))
                if state == "paused" { session.pause() }
            }
            let saved = entry.startTime()
            let time = session.currentTime
            let id = session.entryID
            let playing = session.playWhenReady
            let later = try #require(entry.words.last)

            // A note or a contents anchor later in the chapter, and the chapter's neighbours.
            playback.choosePlace()
            #expect(!playback.isFollowing)
            #expect(playback.listeningPlace != later.nsRange)

            #expect(entry.startTime() == saved)
            #expect(session.currentTime == time)
            #expect(session.entryID == id)
            #expect(session.playWhenReady == playing)
            #expect(session.cuedTime(for: entry.id) == nil)
        }

        @Test func theHighlightOfTheSessionsChapterTakesNewTimingsWhileAnotherChapterIsCurrent() async throws {
            let library = try ImportedLibrary()
            defer { library.cleanUp() }
            let (folder, chapters) = try await importBook(library)
            defer { removeAudio(of: folder) }
            let session = makeSession(library)
            let playback = BookPlayback(session: session, following: false) { id in chapters.first { $0.id == id } }
            let playing = chapters[1]
            playback.show(chapters[0])
            session.play(playing.id)
            playback.refreshSpoken()
            let model = try #require(playback.other)
            #expect(model.entryID == playing.id)
            #expect(!model.wordTokens.isEmpty)
            let stamp = model.timingsStamp

            // The chapter is realigned while the reader shows another one: its stamp changes, so the reader reloads.
            playing.tokens = Data("[]".utf8)
            #expect(model.timingsStamp != stamp)
            playback.reloadTimings()

            #expect(model.wordTokens.isEmpty)
        }
    }
#endif

@Test func closingABookReaderClosesTheSessionsChapterLast() {
    let a = UUID()
    let b = UUID()
    let c = UUID()
    #expect(BookPlayback.closingOrder([a, b, c], sessionEntry: a) == [b, c, a])
    #expect(BookPlayback.closingOrder([a, b, c], sessionEntry: c) == [a, b, c])
    #expect(BookPlayback.closingOrder([a, b], sessionEntry: nil) == [a, b])
    #expect(BookPlayback.closingOrder([a, b], sessionEntry: UUID()) == [a, b])
}
