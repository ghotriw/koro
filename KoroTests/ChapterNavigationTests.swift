import AVFoundation
import BookImport
import Foundation
import SwiftData
import Testing

@testable import Koro
@testable import KoroLibrary

/// How a book's chapters are entered: by themselves, by Next and Previous, from the contents and by Resume
/// (docs/books-playback.md, "Manual moves"), down to where the audio starts.
@MainActor
@Suite struct ChapterNavigationTests {
    private func playback(_ library: BookLibrary) -> BookPlayback {
        let entries = library.entries
        return BookPlayback(session: library.session, following: false) { id in entries.first { $0.id == id } }
    }

    /// What the book reader does for a chapter chosen from the contents, then the press of Play.
    private func openFromContents(_ entry: Entry, in library: BookLibrary) -> BookPlayback {
        let playback = playback(library)
        playback.show(entry)
        playback.prepareCurrent(restorePosition: false)
        return playback
    }

    // MARK: - Contents, then Play

    @Test func aContentsItemNamesNoPlaceInsideTheChapter() throws {
        let library = try BookLibrary(chapters: [.audio])
        defer { library.cleanUp() }

        let opening = ChapterOpening.fromContents(library.entries[0])

        #expect(opening.range == nil)
        #expect(opening.bookEntry == .chapterStart)
    }

    @Test func playAfterTheContentsStartsAtZeroWhateverPlaceTheChapterHad() async throws {
        let library = try BookLibrary(chapters: [.audio, .audio])
        defer { library.cleanUp() }
        let chapter = library.entries[1]
        chapter.recordPosition(seconds: 0.3, duration: 1)
        let playback = openFromContents(chapter, in: library)
        try await library.settle()

        playback.togglePlayback(startingAt: 0)

        #expect(library.session.entryID == chapter.id)
        #expect(library.session.playWhenReady)
        #expect(library.session.currentTime < 0.01)
    }

    @Test func contentsPreviewAndSkipStartAtZeroWhileAnotherChapterPlays() async throws {
        let library = try BookLibrary(chapters: [.audio, .audio])
        defer { library.cleanUp() }
        let session = library.session
        let target = library.entries[1]
        target.recordPosition(seconds: 0.3, duration: 1)
        session.play(library.entries[0].id)
        try await library.settle()

        let playback = openFromContents(target, in: library)
        let player = try #require(playback.player)
        #expect(player.currentTime == 0)
        player.skip(by: 0.1)
        #expect(abs(player.currentTime - 0.1) < 0.01)
        #expect(session.entryID == library.entries[0].id)
        #expect(session.playWhenReady)

        playback.togglePlayback(startingAt: 0)
        try await library.settle()
        #expect(session.entryID == target.id)
        #expect(abs(session.currentTime - 0.1) < 0.02)
    }

    @Test func openingThePausedChapterAtItsStartIsWhereEveryControlPlays() async throws {
        let library = try BookLibrary(chapters: [.audio])
        defer { library.cleanUp() }
        let session = library.session
        let chapter = library.entries[0]
        session.play(chapter.id)
        try await library.settle()
        session.pause()
        session.seek(to: 0.3)
        let playback = openFromContents(chapter, in: library)
        let player = try #require(playback.player)
        #expect(player.currentTime == 0)
        #expect(session.currentTime == 0)

        session.play()
        #expect(session.currentTime < 0.01)
        playback.apply(.startedPlaying)
        session.seek(to: 0.4)
        session.pause()
        let paused = session.currentTime
        #expect(player.currentTime == paused)

        playback.togglePlayback(startingAt: 0)
        #expect(session.playWhenReady)
        #expect(session.currentTime == paused)
    }

    /// A place written by opening alone would be the newest on every device.
    @Test(arguments: [0, 1]) func openingAChapterFromTheContentsWritesNoPlaceBeforeTheUserReadsOrPlays(
        opened: Int
    ) async throws {
        for plays in [true, false] {
            let library = try BookLibrary(chapters: [.audio, .audio])
            defer { library.cleanUp() }
            let session = library.session
            session.play(library.entries[0].id)
            try await library.settle()
            session.pause()
            session.seek(to: 0.6)
            let place = library.folder.readingPlace
            let positions = library.entries.map(\.position)
            #expect(place != nil)

            let chapter = library.entries[opened]
            let playback = openFromContents(chapter, in: library)
            try await library.settle()
            #expect(playback.player?.currentTime == 0)
            // As when the app goes to the background, and when the book is closed.
            session.savePosition()
            #expect(library.folder.readingPlace == place && library.entries.map(\.position) == positions)

            if plays {
                playback.togglePlayback(startingAt: 0)
                #expect(library.folder.readingPlace?.offset == 0)
            } else {
                session.readOn(to: BookPlace(chapter: chapter.id, offset: 3))
                session.settleReading()
            }
            #expect(library.folder.readingPlace != place && library.folder.readingPlace?.entryID == chapter.id)
        }
    }

    @Test(arguments: [88.0, 100.0, 112.0])
    func grabbingTheThumbPreservesTheOffsetAndOnlySeeksAfterMoving(start: Double) {
        var drag = ScrubPosition(start: start, progress: 0.5, width: 200, thumb: 24)
        #expect(drag.target(translation: 0) == nil)
        drag.update(translation: 44)
        #expect(drag.preview == 0.75)
        #expect(drag.target(translation: -44) == 0.25)
        drag.update(translation: 0)
        #expect(drag.preview == 0.5)
        #expect(drag.target(translation: 0) == nil)
    }

    @Test func pressingTheTrackSeeksToThePointerAndClampsAtBothEnds() {
        let drag = ScrubPosition(start: 56, progress: 0.5, width: 200, thumb: 24)
        #expect(drag.target(translation: 0) == 0.25)
        #expect(drag.target(translation: -66) == 0)
        #expect(drag.target(translation: 154) == 1)
    }

    @Test func scrubbingAPlayingFileMovesTheSessionWithoutPausing() async throws {
        let library = try BookLibrary(chapters: [.audio])
        defer { library.cleanUp() }
        let model = PlaybackViewModel(entry: library.entries[0])
        model.attach(to: library.session, restorePosition: false)
        model.togglePlayback()
        try await library.settle()
        model.seekProgress(to: 0.75)
        #expect(abs(library.session.currentTime - 0.75) < 0.02)
        model.seekProgress(to: 0.25)
        #expect(abs(library.session.currentTime - 0.25) < 0.02)
        #expect(model.isPlaying)
    }

    @Test func playAfterScrubbingAPausedChapterUsesTheChosenTime() async throws {
        let library = try BookLibrary(chapters: [.audio])
        defer { library.cleanUp() }
        let playback = openFromContents(library.entries[0], in: library)
        try await library.settle()
        let player = try #require(playback.player)
        player.seekProgress(to: 0.5)
        #expect(!player.isPlaying)
        #expect(abs(player.currentTime - 0.5) < 0.05)
        playback.togglePlayback(startingAt: 0)
        #expect(player.isPlaying)
        #expect(abs(player.currentTime - 0.5) < 0.05)
    }

    /// The ways to open a chapter at its beginning while the session holds its paused stream.
    enum StreamPreview: CaseIterable { case contents, markdown }

    /// The chapter is streamed and paused in the middle, then opened at its beginning.
    private func previewPausedStream(
        _ way: StreamPreview, from offset: Int = 0, in library: BookLibrary
    ) async throws -> (player: PlaybackViewModel, playback: BookPlayback?) {
        let session = library.session
        let chapter = library.entries[0]
        session.play(chapter.id, fromTextOffset: offset)
        try await library.wait { session.liveSpeech?.buffer.timedWords.isEmpty == false }
        session.seekSpeech(to: 17)
        session.pause()
        #expect(session.liveSpeech?.offset == 17)
        switch way {
        case .contents:
            let playback = openFromContents(chapter, in: library)
            return (try #require(playback.player), playback)
        case .markdown:
            let player = PlaybackViewModel(entry: chapter, startsAtBeginning: true)
            player.attach(to: session, restorePosition: false)
            return (player, nil)
        }
    }

    @Test(arguments: StreamPreview.allCases, [1.0, -1.0])
    func aSkipInAPausedStreamOpenedAtItsBeginningCountsFromZero(way: StreamPreview, seconds: Double) async throws {
        let library = try BookLibrary(chapters: [.silent], speech: true)
        let session = library.session
        defer {
            session.shutDown()
            library.cleanUp()
        }
        let (player, playback) = try await previewPausedStream(way, in: library)
        #expect(player.speechProgress == 0)

        player.skip(by: seconds)
        #expect(session.currentTime == max(0, seconds))
        // A second skip continues from the first.
        player.skip(by: 1)
        #expect(session.currentTime == max(0, seconds) + 1)

        if let playback { playback.togglePlayback(startingAt: 0) } else { player.togglePlayback() }
        #expect(session.playWhenReady)
        #expect(session.liveSpeech?.offset == 0)
    }

    @Test func aSkipFromTheBeginningWorksWhenTheStreamStartedInsideTheChapter() async throws {
        let library = try BookLibrary(chapters: [.silent], speech: true)
        let session = library.session
        defer {
            session.shutDown()
            library.cleanUp()
        }
        // The stream speaks only what follows the place it was started at.
        session.synthesize = { text, start, _, stream in
            guard case .word(let first) = start else { return text.utf16.count }
            stream.audio(Array(repeating: 0, count: 10 * SpeechBuffer.hz))
            stream.completed(
                .init(
                    source: first..<text.utf16.count, frames: 0..<(10 * SpeechBuffer.hz),
                    words: BookLibrary.evenWords(of: text, duration: 10).filter { $0.nsRange.location >= first }))
            return text.utf16.count
        }
        let (player, _) = try await previewPausedStream(.contents, from: 11, in: library)

        #expect(session.liveSpeech?.offset == 0)
        player.skip(by: 1)

        // Nothing is made there yet, so the second is estimated from the start of the text, not from "delta".
        #expect(session.liveSpeech?.offset == 11)
    }

    @Test func aPausedStreamPlaysFromThePlaceReadOnTo() async throws {
        let library = try BookLibrary(chapters: [.silent], speech: true)
        let session = library.session
        defer {
            session.shutDown()
            library.cleanUp()
        }
        _ = try await previewPausedStream(.contents, in: library)
        #expect(session.liveSpeech?.offset == 0)

        session.readOn(to: BookPlace(chapter: library.entries[0].id, offset: 12))
        session.play()

        #expect(session.playWhenReady)
        #expect(session.liveSpeech?.offset == 11)
    }

    @Test func markdownPlayUsesTheScrolledPlaceBeforeItIsSaved() async throws {
        let library = try BookLibrary(chapters: [.silent], speech: true)
        let session = library.session
        defer {
            session.shutDown()
            library.cleanUp()
        }
        let chapter = library.entries[0]
        chapter.recordReadingPlace(offset: 7)
        let model = PlaybackViewModel(entry: chapter, startsAtBeginning: true)
        model.attach(to: session, restorePosition: false)
        model.clearPendingStart()
        model.togglePlayback(startingAt: 17)
        #expect(session.liveSpeech?.offset == 17)
    }

    @Test func openingAPlayingMarkdownChapterThenPausingExternallyKeepsThePosition() async throws {
        let library = try BookLibrary(chapters: [.audio])
        defer { library.cleanUp() }
        let session = library.session
        let chapter = library.entries[0]
        session.play(chapter.id)
        try await library.settle()
        session.seek(to: 0.3)
        let model = PlaybackViewModel(entry: chapter, startsAtBeginning: true)
        model.attach(to: session, restorePosition: false)

        session.pause()
        #expect(abs(model.currentTime - 0.3) < 0.02)
        model.togglePlayback()
        #expect(abs(session.currentTime - 0.3) < 0.02)
        #expect(session.playWhenReady)
    }

    @Test func playAfterTheContentsStartsAtZeroWhenTheChapterIsAlreadyLoadedElsewhere() async throws {
        let library = try BookLibrary(chapters: [.audio, .audio])
        defer { library.cleanUp() }
        let session = library.session
        let chapter = library.entries[1]
        session.play(chapter.id)
        try await library.settle()
        session.seek(to: 0.6)
        session.pause()
        let playback = openFromContents(chapter, in: library)

        playback.togglePlayback(startingAt: 0)

        #expect(session.currentTime < 0.01)
        #expect(session.playWhenReady)
    }

    @Test func playAfterTheContentsStartsAtZeroNotAtAFirstWordThatComesLate() async throws {
        let library = try BookLibrary(chapters: [.audio, .silent])
        defer { library.cleanUp() }
        let chapter = library.entries[1]
        try library.installAudio(
            in: chapter, words: BookLibrary.wordsAfterPause(of: chapter.projection.text, lead: 0.8))
        chapter.recordPosition(seconds: 0.3, duration: 1)
        let playback = openFromContents(chapter, in: library)
        try await library.settle()

        playback.togglePlayback(startingAt: 0)

        #expect(library.session.currentTime < 0.01)
    }

    @Test func playAfterTheContentsStreamsFromTheStartOfTheText() async throws {
        let library = try BookLibrary(chapters: [.audio, .silent], speech: true)
        let session = library.session
        defer {
            session.shutDown()
            library.cleanUp()
        }
        let chapter = library.entries[1]
        chapter.recordReadingPlace(offset: 7)
        let playback = openFromContents(chapter, in: library)

        playback.togglePlayback(startingAt: 0)

        #expect(session.entryID == chapter.id)
        #expect(session.liveSpeech?.offset == 0)
    }

    @Test func playAfterTheContentsOfAChapterWithoutAudioWaitsAndStartsAtZeroWhenTheFileArrives() async throws {
        let library = try BookLibrary(chapters: [.audio, .silent])
        defer { library.cleanUp() }
        let session = library.session
        let chapter = library.entries[1]
        chapter.recordReadingPlace(offset: 7)
        let playback = openFromContents(chapter, in: library)

        playback.togglePlayback(startingAt: 0)
        #expect(session.state == .waiting)
        try library.installAudio(
            in: chapter, words: BookLibrary.wordsAfterPause(of: chapter.projection.text, lead: 0.8))
        // Installation loads the player synchronously. Check its start before playback advances.
        #expect(session.state == .preparing)
        #expect(session.currentTime == 0)
        try await library.settle()
        #expect(session.entryID == chapter.id)
        #expect(session.state == .ready)
        #expect(session.playWhenReady)
    }

    @Test func playOfAFreeReaderAtAWordStillStartsAtThatWord() async throws {
        let library = try BookLibrary(chapters: [.audio, .silent])
        defer { library.cleanUp() }
        let chapter = library.entries[1]
        try library.installAudio(
            in: chapter, words: BookLibrary.wordsAfterPause(of: chapter.projection.text, lead: 0.8))
        let playback = playback(library)
        playback.show(chapter)
        let word = try #require(chapter.words.first)

        playback.togglePlayback(startingAt: word.nsRange.location + 6)

        #expect(library.session.currentTime > word.startTime)
    }

    @Test(arguments: [false, true])
    func firstPlayOfAMarkdownChapterHonoursASkipBeforePlay(skip: Bool) async throws {
        let library = try BookLibrary(chapters: [.audio])
        defer { library.cleanUp() }
        let session = library.session
        let chapter = library.entries[0]
        session.play(chapter.id)
        try await library.settle()
        session.pause()
        session.seek(to: 0.3)
        let model = PlaybackViewModel(entry: chapter, startsAtBeginning: true)
        model.attach(to: session, restorePosition: false)
        #expect(model.currentTime == 0)
        if skip { model.skip(by: 0.2) }
        model.togglePlayback()
        #expect(session.playWhenReady)
        #expect(abs(session.currentTime - (skip ? 0.2 : 0)) < 0.01)
    }

    @Test func aSkipOverridesTheShownTextUntilPlay() async throws {
        let library = try BookLibrary(chapters: [.audio])
        defer { library.cleanUp() }
        let playback = openFromContents(library.entries[0], in: library)
        try await library.settle()
        playback.player?.skip(by: 0.25)
        playback.togglePlayback(startingAt: 0)
        #expect(abs(library.session.currentTime - 0.25) < 0.01)
    }

    @Test func tappingTheFirstWordWhileWaitingUsesItsTimingWhenAudioArrives() async throws {
        let library = try BookLibrary(chapters: [.silent], speech: true)
        let session = library.session
        defer {
            session.shutDown()
            library.cleanUp()
        }
        session.queue.work.modelAvailable = { _ in false }
        let chapter = library.entries[0]
        let model = PlaybackViewModel(entry: chapter)
        model.bind(to: session)
        model.seekToWord(at: NSRange(location: 0, length: 5))
        #expect(session.state == .waiting)
        try library.installAudio(
            in: chapter, words: BookLibrary.wordsAfterPause(of: chapter.projection.text, lead: 0.8))
        try await library.settle()
        #expect(abs(session.currentTime - 0.8) < 0.02)
    }

    // MARK: - The progress at which a move asks

    @Test(arguments: [(0, 100, false), (99, 10_000, false), (1, 100, true), (101, 10_000, true), (50, 100, true)])
    func aMoveAsksFromOnePercentOfTheChapter(part: Int, whole: Int, asks: Bool) {
        let progress = PlaybackSession.share(part, of: whole)

        #expect(PlaybackSession.movingNeedsConfirmation(progress: progress) == asks)
    }

    @Test func theProgressOfAFileChapterIsItsTimeOverItsDuration() async throws {
        let library = try BookLibrary(chapters: [.audio, .audio])
        defer { library.cleanUp() }
        let session = library.session
        session.play(library.entries[0].id)
        try await library.settle()
        let duration = try #require(session.duration)

        session.seek(to: 0)
        #expect(session.chapterProgress == 0)
        session.pause()
        #expect(session.requestMove(.forward))
        try await library.settle()
        #expect(session.entryID == library.entries[1].id)
        session.seek(to: duration * 0.5)
        #expect(abs(session.chapterProgress - 0.5) < 0.05)
    }

    // MARK: - Asking, declining, confirming

    @Test func aChapterWaitingForItsAudioAsksFromThePlaceTheUserChoseAndDecliningKeepsTheWait() async throws {
        let library = try BookLibrary(chapters: [.silent, .audio])
        defer { library.cleanUp() }
        let session = library.session
        let model = PlaybackViewModel(entry: library.entries[0], startsAtBeginning: true)
        model.attach(to: session, restorePosition: false)
        model.togglePlayback(startingAt: 10)
        #expect(session.state == .waiting)
        #expect(session.hasNeighbour(.forward))
        #expect(!session.hasNeighbour(.backward))
        model.togglePlayback(startingAt: 12)
        #expect(!session.playWhenReady)
        model.togglePlayback()
        #expect(session.playWhenReady)

        #expect(!session.requestMove(.forward))
        #expect(session.pendingMove?.direction == .forward)
        session.cancelPendingMove()

        #expect(session.state == .waiting)
        #expect(session.entryID == library.entries[0].id)
        #expect(session.playWhenReady)
    }

    @Test func waitingAtASavedPlaceAsksBeforeLeavingTheChapter() throws {
        let library = try BookLibrary(chapters: [.silent, .audio])
        defer { library.cleanUp() }
        let session = library.session
        let chapter = library.entries[0]
        chapter.recordReadingPlace(offset: 10)
        session.play(chapter.id)
        #expect(session.state == .waiting)
        #expect(library.folder.readingPlace?.offset == 10)
        #expect(!session.requestMove(.forward))
        #expect(session.pendingMove?.direction == .forward)
        session.cancelPendingMove()
        #expect(session.entryID == chapter.id)
        #expect(chapter.readingPlace == 10)
    }

    @Test func aChapterWaitingAtItsExplicitStartIgnoresTheSavedPlace() async throws {
        let library = try BookLibrary(chapters: [.silent, .audio])
        defer { library.cleanUp() }
        let session = library.session
        library.entries[0].recordReadingPlace(offset: 10)
        session.play(library.entries[0].id, fromTextOffset: 0)
        #expect(session.state == .waiting)

        #expect(session.requestMove(.forward))

        #expect(session.entryID == library.entries[1].id)
    }

    @Test func anAutomaticAdvanceWhileTheQuestionIsOpenWithdrawsIt() async throws {
        let library = try BookLibrary(chapters: [.audio, .audio, .audio])
        defer { library.cleanUp() }
        let session = library.session
        session.play(library.entries[0].id)
        try await library.settle()
        session.seek(to: 0.5)
        #expect(!session.requestMove(.forward))
        #expect(session.pendingMove != nil)

        try await library.endCurrentItem()

        #expect(session.entryID == library.entries[1].id)
        #expect(session.pendingMove == nil)
        #expect(!session.confirmPendingMove())
        #expect(session.entryID == library.entries[1].id)
    }

    // MARK: - Collections

    @Test func collectionsMoveAtOnceFromTheMiddleAndOpenAtTheSavedPosition() async throws {
        let library = try BookLibrary(chapters: [.audio, .audio], kind: .collection)
        defer { library.cleanUp() }
        let session = library.session
        let next = library.entries[1]
        next.recordPosition(seconds: 0.3, duration: 1)
        session.play(library.entries[0].id)
        try await library.settle()
        session.seek(to: 0.5)

        #expect(session.requestMove(.forward))
        #expect(session.pendingMove == nil)
        try await library.settle()

        #expect(session.entryID == next.id)
        #expect(abs(session.currentTime - 0.3) < 0.05)
    }

    @Test func aCollectionKeepsItsSavedPositionAtAnAutomaticAdvance() async throws {
        let library = try BookLibrary(chapters: [.audio, .audio], kind: .collection)
        defer { library.cleanUp() }
        let session = library.session
        let next = library.entries[1]
        next.recordPosition(seconds: 0.3, duration: 1)
        session.play(library.entries[0].id)

        try await library.endCurrentItem()
        try await library.settle()

        #expect(session.entryID == next.id)
        #expect(abs(session.currentTime - 0.3) < 0.05)
    }
}
