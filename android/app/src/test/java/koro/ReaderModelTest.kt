package koro

import androidx.compose.runtime.mutableStateOf
import androidx.compose.ui.text.TextRange
import java.io.IOException
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.test.StandardTestDispatcher
import kotlinx.coroutines.test.TestScope
import kotlinx.coroutines.test.advanceUntilIdle
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import uniffi.koro.ButtonSource
import uniffi.koro.LibraryException
import uniffi.koro.PlayerAnswer
import uniffi.koro.PlayerButton
import uniffi.koro.PlayerEvent
import uniffi.koro.PlayerShown
import uniffi.koro.PlayerState
import uniffi.koro.ReaderEvent
import uniffi.koro.ReaderMove
import uniffi.koro.ReadingPlace
import uniffi.koro.ShownReader
import uniffi.koro.SpokenWord
import uniffi.koro.TextIdentity
import uniffi.koro.TextRange as NoteRange
import uniffi.koro.TextTarget
import uniffi.koro.WaitingFor

@OptIn(ExperimentalCoroutinesApi::class)
class ReaderModelTest {
    private class Line : ReadingLine {
        var offset = 0
        /** The user drags the text while it is brought to a place. */
        var isTaken = false
        /** Waited for before a place is shown. */
        var gate: CompletableDeferred<Unit>? = null
        /** Where the last screen of the text begins. */
        var end = Int.MAX_VALUE
        /** What is at the line while the first screen of the text is shown. */
        var start = 0
        override fun current() = offset
        override suspend fun show(offset: Int) {
            gate?.await()
            this.offset = offset.coerceIn(start, end)
            if (isTaken) throw CancellationException()
        }
        override suspend fun reveal(offset: Int) = show(offset)
    }

    private val core = FakeCore()
    private val line = Line()
    private val left = mutableStateOf<Int?>(null)
    private val origin = mutableStateOf<Int?>(null)
    private val returnTarget = mutableStateOf<Int?>(null)
    private val was = mutableStateOf<Known?>(null)
    private val text = ReaderText(book(listOf("One [link] one", "More"), listOf("Two two two"), listOf("Three")))
    private val second = text.chapters[1].start.toInt()

    private val player = FakePlayer()
    private val opened = mutableListOf<Opening>()
    private lateinit var library: LibraryModel
    private lateinit var model: ReaderModel

    private fun TestScope.reader(text: ReaderText = this@ReaderModelTest.text, place: Opening.Place = Opening.Place.Saved, at: Int = 0, saved: Int = at) {
        val main = CoroutineScope(StandardTestDispatcher(testScheduler))
        library = library(core, main, StandardTestDispatcher(testScheduler), player)
        library.open()
        val shown = OpenedText("", "book", text, emptyMap(), at, isChosen = place != Opening.Place.Saved || at != saved, saved)
        model = ReaderModel(library, main, text, line, library.player.reader(), "book", left, origin, returnTarget, was, open = { opened += it }, browse = {})
        model.begin(shown, place)
        advanceUntilIdle()
    }

    private fun linkTo(entry: String, offset: Int) { core.target = TextTarget.Place(ReadingPlace(entry, offset.toUInt())) }

    private fun TestScope.follow(link: Int = 0) {
        model.follow(text.links(link).single())
        advanceUntilIdle()
    }

    private fun readTo(entry: String, offset: Int) = ReaderEvent.ReadTo(placeIn(entry, offset))

    /** The core answers the next event with this. */
    private fun TestScope.show(shown: PlayerShown) {
        player.answer = { PlayerAnswer(emptyList(), shown, false, false) }
        library.player.send(PlayerEvent.CameToFront)
        testScheduler.runCurrent()
        player.answer = { PlayerAnswer(emptyList(), null, false, false) }
    }

    private fun shownReader(entry: String, follows: Boolean = true, isAway: Boolean = false, along: SpokenWord? = null, go: ReaderMove? = null) =
        ShownReader(model.playback.id, follows, isAway, entry, true, true, true, true, true, false, 0.0, 10.0, 0.0, along, go)

    private fun word(entry: String, start: Int, end: Int, text: String = entry) =
        SpokenWord(entry, start.toUInt(), end.toUInt(), TextIdentity(1u, text))

    @Test fun onlyReadingOnIsTold() = runTest {
        reader()
        assertEquals(PlayerEvent.Reader(1u, ReaderEvent.Opened("book", placeIn("0", 0), false)), player.events.last())
        model.tellPlace()
        model.goTo(text.chapters[1])
        advanceUntilIdle()
        model.tellPlace()
        advanceUntilIdle()
        assertEquals(listOf(ReaderEvent.ChapterOpened(placeIn("1", 0))), player.read)
        assertEquals(second, left.value)
        line.offset = second + 4
        model.tellPlace()
        advanceUntilIdle()
        assertEquals(readTo("1", 4), player.read.last())
    }

    /** The first screen cannot be scrolled, so the line is further down than the user is. */
    @Test fun theStartIsThePlaceUntilTheUserReadsOn() = runTest {
        line.start = second + 2
        reader()
        assertEquals(0, model.place)
        model.tellPlace()
        advanceUntilIdle()
        assertEquals(emptyList<ReaderEvent>(), player.read)
        // A new activity opens it there too, and not at the line.
        assertEquals(0, left.value)
        line.offset = second + 4
        assertEquals(second + 4, model.place)
        model.tellPlace()
        advanceUntilIdle()
        assertEquals(listOf(readTo("1", 4)), player.read)
        assertEquals(second + 4, left.value)
    }

    @Test fun reflowDoesNotReportTheTemporaryLineAsRead() = runTest {
        reader(at = second + 4)
        model.beforeStyleChange()
        line.offset = second + 1
        model.tellPlace()
        assertEquals(second + 4, model.place)
        model.afterStyleChange()
        advanceUntilIdle()
        assertEquals(second + 4, line.offset)
        assertEquals(emptyList<ReaderEvent>(), player.read)
    }

    @Test fun playbackAdvancesDuringStyleChangeWithoutReportingReading() = runTest {
        reader()
        model.beforeStyleChange()
        show(shown("1", shownReader("1", along = word("1", 4, 7)), word = word("1", 4, 7)))
        line.offset = second + 1
        model.afterStyleChange()
        advanceUntilIdle()
        assertEquals(second + 4, line.offset)
        assertEquals(emptyList<ReaderEvent>(), player.read)
    }

    @Test fun anotherSizeShowsTheSamePlace() = runTest {
        reader(at = second + 4)
        // The lines break elsewhere.
        line.offset = second + 1
        model.resized(second + 4)
        assertEquals(second + 4, model.place)
        advanceUntilIdle()
        assertEquals(second + 4, line.offset)
        model.tellPlace()
        advanceUntilIdle()
        assertEquals(emptyList<ReaderEvent>(), player.read)
    }

    /** The phone is turned before the text has rested long enough to tell it. */
    @Test fun anotherSizeKeepsWhatWasJustScrolledTo() = runTest {
        reader()
        line.offset = 4
        val before = model.place
        line.offset = 2
        model.resized(before)
        advanceUntilIdle()
        assertEquals(listOf(readTo("0", 4)), player.read)
        assertEquals(4, line.offset)
        assertEquals(4, left.value)
    }

    /** The user has just touched the text, so it does not go along with the sound. */
    @Test fun anotherSizeDoesNotGoToTheSoundWhileTheTextIsHeld() = runTest {
        reader()
        model.held(true)
        show(shown("1", shownReader("1", along = word("1", 4, 7)), word = word("1", 4, 7)))
        assertEquals(0, model.place)
        model.resized(model.place)
        testScheduler.runCurrent()
        assertEquals(0, line.offset)
        assertEquals(emptyList<ReaderEvent>(), player.read)
        // Let go, it does.
        model.held(false)
        advanceUntilIdle()
        assertEquals(second + 4, line.offset)
    }

    /** As when the player bar comes into a short window while a text opens. */
    @Test fun anotherSizeDuringAMoveDoesNotEndIt() = runTest {
        reader()
        line.gate = CompletableDeferred()
        model.goTo(text.chapters[1])
        testScheduler.runCurrent()
        model.resized(0)
        line.gate!!.complete(Unit)
        advanceUntilIdle()
        assertEquals(listOf(ReaderEvent.ChapterOpened(placeIn("1", 0))), player.read)
        assertEquals(second, line.offset)
        assertEquals(second, model.place)
    }

    @Test fun aPlaceComesBeforeTheButton() = runTest {
        reader()
        line.offset = 4
        library.player.press(PlayerButton.Play, ButtonSource.MiniPlayer)
        advanceUntilIdle()
        assertEquals(
            listOf(PlayerEvent.Reader(1u, readTo("0", 4)), PlayerEvent.Button(ButtonSource.MiniPlayer, PlayerButton.Play)),
            player.events.takeLast(2),
        )
    }

    /** Else the place would come after the word, and a chapter that waits for its audio would start there. */
    @Test fun aPlaceComesBeforeTheTap() = runTest {
        reader()
        line.offset = 4
        model.tap(second + 4)
        advanceUntilIdle()
        model.tellPlace()
        advanceUntilIdle()
        assertEquals(listOf(readTo("0", 4), ReaderEvent.WordTapped(placeIn("1", 4))), player.read)
    }

    /** The activity is a new one, or the process. */
    @Test fun aLinkIsStillNoReadingInANewActivity() = runTest {
        reader()
        show(shown("0", shownReader("0")))
        linkTo("1", 4)
        follow()
        show(shown("0", shownReader("0", isAway = true)))
        assertEquals(Known(follows = true, isAway = true), was.value)
        model.end()
        player.events.clear()
        // The core says first that the reader follows, and only then that it is away.
        player.answer = { event ->
            val isAway = (event as? PlayerEvent.Reader)?.event == ReaderEvent.LinkFollowed
            val one = ShownReader(1u, true, isAway, "0", true, true, true, true, true, false, 0.0, 10.0, 0.0, word("0", 9, 10).takeIf { !isAway }, null)
            PlayerAnswer(emptyList(), shown("0", one, word = word("0", 9, 10)), false, false)
        }
        reader(at = second + 4, saved = 9)
        assertEquals(
            listOf(ReaderEvent.Opened("book", placeIn("0", 9), false), ReaderEvent.LinkFollowed),
            player.events.mapNotNull { (it as? PlayerEvent.Reader)?.event },
        )
        // The text stays, and so does the way back.
        assertEquals(listOf(second + 4, 0), listOf(line.offset, origin.value))
        assertNull(model.follow)
        player.answer = { PlayerAnswer(emptyList(), null, false, false) }
        model.goBack()
        advanceUntilIdle()
        assertEquals(ReaderEvent.WentBack(placeIn("0", 0)), player.read.last())
    }

    /** The word is in the middle of the line that is kept. */
    @Test fun aReaderThatFollowsGoesOnInANewActivity() = runTest {
        reader()
        show(shown("1", shownReader("1", along = word("1", 4, 7)), word = word("1", 4, 7)))
        model.end()
        player.events.clear()
        reader(at = second, saved = second + 4)
        assertEquals(PlayerEvent.Reader(1u, ReaderEvent.Opened("book", placeIn("1", 4), false)), player.events.last())
        assertEquals(second + 4, line.offset)
    }

    @Test fun dismissingKeepsTheLinkAcrossRecreationWithoutShowingTheButtonAgain() = runTest {
        reader()
        line.offset = 2
        linkTo("1", 4)
        follow()
        show(shown("0", shownReader("0", follows = false, isAway = true)))
        model.dismissReturn()
        assertEquals(2, origin.value)
        assertEquals(second + 4, line.offset)
        model.end()
        player.events.clear()

        reader(at = second + 4, saved = 0)
        assertEquals(listOf(ReaderEvent.LinkFollowed), player.read)
        assertEquals(second + 4, line.offset)
        assertEquals(2, origin.value)
        assertTrue(!model.showsReturn)

        show(shown("0", shownReader("0", follows = false, isAway = true)))
        linkTo("0", 8)
        follow()
        assertTrue(model.showsReturn)
        assertEquals(2, origin.value)
        assertEquals(second + 4, returnTarget.value)
        model.end()
        player.events.clear()

        reader(at = 8, saved = 0)
        assertEquals(PlayerEvent.Reader(1u, ReaderEvent.Opened("book", placeIn("0", 2), true)), player.events.first { it is PlayerEvent.Reader })
        assertEquals(listOf(ReaderEvent.LinkFollowed), player.read)
        assertEquals(8, line.offset)
        model.goBack()
        advanceUntilIdle()
        assertEquals(second + 4, line.offset)
        assertEquals(ReaderEvent.ReturnedToLink(placeIn("1", 4)), player.read.last())
        assertTrue(!model.showsReturn)
    }

    @Test fun readingOnIsReportedBeforeReturningToAnIntermediateLink() = runTest {
        reader()
        linkTo("1", 4)
        follow()
        show(shown("0", shownReader("0", follows = false, isAway = true)))
        model.dismissReturn()
        linkTo("0", 8)
        follow()
        line.offset = 9
        model.goBack()
        advanceUntilIdle()
        assertEquals(second + 4, line.offset)
        assertEquals(listOf(readTo("0", 9), ReaderEvent.ReturnedToLink(placeIn("1", 4))), player.read.takeLast(2))
    }

    @Test fun aFreeReaderThatFollowedALinkKeepsItsPlaceInANewActivity() = runTest {
        origin.value = 4
        was.value = Known(follows = false, isAway = true)
        reader(at = second, saved = 0)
        assertEquals(PlayerEvent.Reader(1u, ReaderEvent.Opened("book", placeIn("0", 4), true)), player.events.dropLast(1).last())
        assertEquals(listOf(ReaderEvent.LinkFollowed), player.read)
    }

    /** The user read on, so it is not away any more, and can still go back. */
    @Test fun aWayBackAloneIsNoLink() = runTest {
        origin.value = 4
        reader(at = second)
        assertEquals(PlayerEvent.Reader(1u, ReaderEvent.Opened("book", placeIn("1", 0), false)), player.events.last())
        assertEquals(4, origin.value)
    }

    @Test fun aLinkHasAWayBack() = runTest {
        reader()
        line.offset = 4
        linkTo("1", 4)
        follow()
        assertEquals(second + 4, line.offset)
        assertEquals(4, origin.value)
        model.goBack()
        advanceUntilIdle()
        assertEquals(4, line.offset)
        assertNull(origin.value)
        // Where the user was, and not where the link leads.
        assertEquals(listOf(readTo("0", 4), ReaderEvent.LinkFollowed, ReaderEvent.WentBack(placeIn("0", 4))), player.read)
    }

    @Test fun aSecondTapDoesNotMoveTheWayBack() = runTest {
        reader()
        line.gate = CompletableDeferred()
        linkTo("1", 4)
        repeat(2) {
            model.follow(text.links(0).single())
            testScheduler.runCurrent()
        }
        line.gate?.complete(Unit)
        advanceUntilIdle()
        assertEquals(0, origin.value)
        assertEquals(listOf(ReaderEvent.LinkFollowed), player.read)
    }

    @Test fun aFingerOnTheTextKeepsTheWayBack() = runTest {
        reader()
        line.isTaken = true
        linkTo("1", 4)
        follow()
        assertEquals(0, origin.value)
        model.goBack()
        advanceUntilIdle()
        assertEquals(0, origin.value)
        assertEquals(listOf(ReaderEvent.LinkFollowed), player.read)
    }

    /** The place before the first of them is the one the player still has, until the user reads on. */
    @Test fun linksOneAfterTheOtherLeadBackToTheFirst() = runTest {
        reader()
        line.offset = 2
        linkTo("1", 4)
        follow()
        show(shown("0", shownReader("0", isAway = true)))
        linkTo("0", 8)
        follow()
        assertEquals(listOf(8, 2), listOf(line.offset, origin.value))
        // What the user has just read comes first, and the answer to it is waited for.
        line.offset = 6
        linkTo("1", 4)
        player.answer = { PlayerAnswer(emptyList(), shown("0", shownReader("0", follows = false), isWanted = false), false, false) }
        follow()
        assertEquals(6, origin.value)
    }

    /** While the sound plays on, the core takes no other place from a reader that is away. */
    @Test fun theWayBackStaysWhenAChapterIsChosenWhileTheSoundPlays() = runTest {
        reader()
        linkTo("1", 4)
        for (isAway in listOf(true, false)) {
            follow()
            player.answer = {
                PlayerAnswer(emptyList(), shown("0", shownReader("0", follows = isAway, isAway = isAway), isWanted = isAway), false, false)
            }
            model.goTo(text.chapters[1])
            advanceUntilIdle()
            assertEquals(isAway, origin.value != null)
            player.answer = { PlayerAnswer(emptyList(), null, false, false) }
        }
    }

    /** Next asks first, and a tap can be on no word. */
    @Test fun theWayBackStaysUntilThePlayerGoesOn() = runTest {
        reader()
        show(shown("0", shownReader("0")))
        linkTo("1", 4)
        follow()
        show(shown("0", shownReader("0", isAway = true)))
        model.tap(second)
        show(shown("0", shownReader("0", isAway = true), word = word("0", 5, 7)))
        assertEquals(0, origin.value)
        show(shown("1", shownReader("1")))
        assertNull(origin.value)
    }

    @Test fun aNoteIsAPlaceTheUserChose() = runTest {
        reader()
        origin.value = 3
        line.end = 2
        // On the last screen, so the line is above it.
        model.goTo(note("n", "2", NoteRange(3u, 5u)))
        advanceUntilIdle()
        model.tellPlace()
        advanceUntilIdle()
        assertEquals(listOf(ReaderEvent.PlaceChosen(placeIn("2", 3))), player.read)
        assertNull(origin.value)
        line.offset = 1
        model.tellPlace()
        advanceUntilIdle()
        assertEquals(readTo("0", 1), player.read.last())
    }

    @Test fun aNoteWithoutAPlaceLeadsToItsChapter() = runTest {
        reader()
        model.goTo(note("n", "1", null))
        advanceUntilIdle()
        assertEquals(second, line.offset)
        assertEquals(listOf(ReaderEvent.ChapterOpened(placeIn("1", 0))), player.read)
    }

    private val broken = ReaderText(unreadable(book(listOf("One"), listOf(""), listOf("Three and more")), 1))

    @Test fun aNoteInAChapterThatCannotBeReadTellsNoPlace() = runTest {
        reader(broken)
        model.goTo(note("n", "1", NoteRange(9u, 12u)))
        advanceUntilIdle()
        assertEquals(broken.chapters[1].start.toInt(), line.offset)
        assertEquals(emptyList<Any>(), player.read)
    }

    @Test fun aReaderThatOpensOnAnUnreadableChapterIsKnownLater() = runTest {
        val start = broken.chapters[1].start.toInt()
        reader(broken, at = start)
        assertTrue(player.events.none { it is PlayerEvent.Reader })
        val third = broken.chapters[2].start.toInt()
        model.tap(third + 2)
        advanceUntilIdle()
        assertEquals(
            listOf(ReaderEvent.Opened("book", placeIn("2", 2), true), ReaderEvent.WordTapped(placeIn("2", 2))),
            player.events.mapNotNull { (it as? PlayerEvent.Reader)?.event },
        )
    }

    @Test fun aNoteOutsideTheFlowOpensItsChapter() = runTest {
        reader()
        core.entries = listOf(chapter("aux", isPrimary = false))
        line.offset = 4
        model.goTo(note("n", "aux", NoteRange(2u, 5u)))
        advanceUntilIdle()
        assertEquals(listOf(Opening("aux", isBook = false, Opening.Place.Chosen("aux", 2, 1, "aux"))), opened)
        assertEquals(listOf(readTo("0", 4)), player.read)
        assertEquals(4, line.offset)
    }

    @Test fun aTextOpenedAtANoteTellsThatItWasChosen() = runTest {
        reader(place = Opening.Place.Chosen("1", 4, 1, "1"), at = second + 4)
        assertEquals(listOf(ReaderEvent.PlaceChosen(placeIn("1", 4))), player.read)
    }

    /** The text was edited after the note was read. */
    @Test fun thePlaceOfANoteInAnotherTextIsNotTaken() = runTest {
        reader(place = Opening.Place.Chosen("1", 4, 1, "before"), at = second)
        assertEquals(emptyList<Any>(), player.read)
        val old = note("n", "2", NoteRange(3u, 5u)).copy(text = TextIdentity(1u, "before"))
        model.goTo(old)
        advanceUntilIdle()
        assertEquals(text.chapters[2].start.toInt(), line.offset)
        assertEquals(listOf(ReaderEvent.ChapterOpened(placeIn("2", 0))), player.read)
    }

    @Test fun aNoteStaysInItsChapter() = runTest {
        reader()
        assertNull(model.newNote(TextRange(second - 3, second + 3)))
        val note = model.newNote(TextRange(second + 4, second + 7))!!
        assertEquals(listOf("1", 4u, 7u), listOf(note.entry, note.startOffset, note.endOffset))
    }

    // The sound.

    @Test fun theTextGoesWithTheWordOnlyWhenItFollows() = runTest {
        reader()
        show(shown("1", shownReader("1", along = word("1", 4, 7)), word = word("1", 4, 7)))
        assertEquals(TextRange(second + 4, second + 7), text.spoken)
        assertEquals(second + 4, line.offset)
        // Nothing is spoken yet in the next chapter.
        show(shown("2", shownReader("2", along = word("2", 0, 1))))
        assertNull(text.spoken)
        assertEquals(text.chapters[2].start.toInt(), line.offset)
        // To go along is not to read.
        model.tellPlace()
        advanceUntilIdle()
        assertEquals(emptyList<Any>(), player.read)
        show(shown("1", shownReader("1", follows = false), word = word("1", 4, 7)))
        assertEquals(TextRange(second + 4, second + 7), text.spoken)
        assertNull(model.follow)
        assertEquals(text.chapters[2].start.toInt(), line.offset)
        show(shown("1", shownReader("1", along = word("1", 4, 7, text = "edited")), word = word("1", 4, 7, text = "edited")))
        assertNull(text.spoken)
        assertNull(model.follow)
    }

    @Test fun theTextWaitsForTheUser() = runTest {
        reader()
        show(shown("0", shownReader("0", along = word("0", 4, 8)), word = word("0", 4, 8)))
        model.held(true)
        line.offset = second
        testScheduler.advanceTimeBy(10_000)
        show(shown("0", shownReader("0", along = word("0", 9, 10)), word = word("0", 9, 10)))
        assertEquals(second, line.offset)
        model.held(false)
        testScheduler.advanceTimeBy(2900)
        show(shown("0", shownReader("0", along = word("0", 11, 14)), word = word("0", 11, 14)))
        assertEquals(second, line.offset)
        // Also when no other word comes.
        testScheduler.advanceTimeBy(200)
        assertEquals(11, line.offset)
        model.scrolled()
        text.selection = TextRange(0, 3)
        line.offset = second
        testScheduler.advanceTimeBy(20_000)
        assertEquals(second, line.offset)
        text.selection = null
        testScheduler.advanceTimeBy(3100)
        assertEquals(11, line.offset)
    }

    /** No word is spoken there, so it is no place to come back to. */
    @Test fun theTextStaysWhereAChapterWaitsForItsAudio() = runTest {
        reader()
        val waiting = shown("1", shownReader("1", along = word("1", 4, 5))).copy(state = PlayerState.Waiting(WaitingFor.MODEL))
        show(waiting)
        assertEquals(second + 4, line.offset)
        // The user reads elsewhere, and is not brought back.
        model.held(true)
        model.held(false)
        line.offset = 2
        testScheduler.advanceTimeBy(10_000)
        show(waiting)
        assertEquals(2, line.offset)
    }

    @Test fun thePlayerSendsTheTextOnce() = runTest {
        reader()
        origin.value = 3
        val go = ReaderMove(7u, placeIn("1", 4))
        show(shown("1", shownReader("1", go = go), isWanted = false))
        advanceUntilIdle()
        assertEquals(second + 4, line.offset)
        assertNull(origin.value)
        line.offset = 0
        show(shown("1", shownReader("1", follows = false, go = go), isWanted = false))
        advanceUntilIdle()
        assertEquals(0, line.offset)
    }

    /** The slider of a text without audio is a place the user chose, also after a link. */
    @Test fun thePlayerSendsAReaderThatIsAwayAndItsWayBackStays() = runTest {
        reader()
        origin.value = 3
        for ((number, isAway) in listOf(7uL to true, 8uL to false)) {
            val go = ReaderMove(number, placeIn("1", 4))
            show(shown("0", shownReader("1", follows = false, isAway = isAway, go = go)))
            advanceUntilIdle()
            assertEquals(second + 4, line.offset)
            assertEquals(isAway, origin.value != null)
        }
    }

    /** A chapter outside the flow was read over it, and the sound went on. */
    @Test fun aTextThatWasUnderAnotherComesBackToTheSound() = runTest {
        reader()
        model.end()
        show(shown("1", shownReader("1", along = word("1", 4, 7)), word = word("1", 4, 7)))
        assertEquals(0, line.offset)
        val text = OpenedText("", "book", text, emptyMap(), 2, isChosen = true)
        model.begin(text, Opening.Place.Saved)
        advanceUntilIdle()
        assertEquals(second + 4, line.offset)
        assertEquals(listOf(ReaderEvent.Shown), player.read)
        library.player.close(model.playback)
        library.player.close(model.playback)
        advanceUntilIdle()
        assertEquals(listOf(ReaderEvent.Shown, ReaderEvent.Closed), player.read)
    }

    // Opening.

    @Test fun onlyATextThatWasDeletedIsGone() = runTest {
        val library = library(core, backgroundScope, StandardTestDispatcher(testScheduler))
        library.open()
        val book = Opening("book", isBook = true)
        for (error in listOf(LibraryException.FolderDeleted(), LibraryException.EntryDeleted())) {
            core.unreadable = error
            assertEquals(Opened.Gone, library.open(book, null))
        }
        // Any other failure says nothing about whether it is there, and it can be tried again.
        core.unreadable = IOException("Not now")
        assertEquals("Not now", (library.open(book, null) as Opened.Failed).reason)
        assertNull(library.problem)
        core.unreadable = null
        assertEquals("Text", (library.open(book, 2) as Opened.Shown).text.text.text)
    }

    /** Where this reader was goes before where it was opened first, and the core has to know whether that is the user's place. */
    @Test fun aTextOpensWhereThisReaderWas() {
        core.text = book(listOf("Text"), listOf("More"))
        core.saved = ReadingPlace("1", 2u)
        fun open(place: Opening.Place, left: Int?) = openText(core, Opening("book", isBook = true, place), left).run { offset to isChosen }
        assertEquals(7 to false, open(Opening.Place.Saved, null))
        assertEquals(6 to true, open(Opening.Place.Chosen("1", 1, 1, "1"), null))
        assertEquals(7 to false, open(Opening.Place.Chosen("1", 1, 1, "1"), 7))
        assertEquals(3 to true, open(Opening.Place.Saved, 3))
        // A note of the text before an edit.
        assertEquals(5 to true, open(Opening.Place.Chosen("1", 1, 1, "before"), null))
    }
}
