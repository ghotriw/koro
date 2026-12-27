package koro

import androidx.compose.runtime.mutableStateOf
import androidx.compose.ui.text.TextRange
import java.io.IOException
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.test.StandardTestDispatcher
import kotlinx.coroutines.test.TestScope
import kotlinx.coroutines.test.advanceUntilIdle
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test
import uniffi.koro.LibraryException
import uniffi.koro.ReadingPlace
import uniffi.koro.TextRange as NoteRange
import uniffi.koro.TextTarget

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
        override fun current() = offset
        override suspend fun show(offset: Int) {
            gate?.await()
            this.offset = minOf(offset, end)
            if (isTaken) throw CancellationException()
        }
    }

    private val core = FakeCore()
    private val line = Line()
    private val left = mutableStateOf<Int?>(null)
    private val origin = mutableStateOf<Int?>(null)
    private val text = ReaderText(book(listOf("One [link] one", "More"), listOf("Two two two"), listOf("Three")))
    private val second = text.chapters[1].start.toInt()

    private suspend fun TestScope.reader(
        text: ReaderText = this@ReaderModelTest.text,
        io: CoroutineDispatcher = StandardTestDispatcher(testScheduler),
    ): ReaderModel {
        val main = CoroutineScope(StandardTestDispatcher(testScheduler))
        val library = LibraryModel(FakeSource(core), main, io)
        library.open()
        val model = ReaderModel(library, main, text, line, left, origin, open = { opened += it }, browse = {})
        model.show(0)
        return model
    }

    private val opened = mutableListOf<Opening>()

    private fun linkTo(entry: String, offset: Int) { core.target = TextTarget.Place(ReadingPlace(entry, offset.toUInt())) }

    @Test fun onlyReadingOnSavesThePlace() = runTest {
        val model = reader()
        model.save()
        model.goTo(text.chapters[1])
        advanceUntilIdle()
        model.save()
        advanceUntilIdle()
        assertEquals(emptyList<Any>(), core.places)
        assertEquals(second, left.value)
        line.offset = second + 4
        model.save()
        advanceUntilIdle()
        assertEquals(listOf("1" to 4), core.places)
    }

    @Test fun aLinkHasAWayBack() = runTest {
        val model = reader()
        line.offset = 4
        linkTo("1", 4)
        model.follow(text.links(0).single())
        advanceUntilIdle()
        assertEquals(second + 4, line.offset)
        assertEquals(4, origin.value)
        // Where the user was, and not where the link leads.
        assertEquals(listOf("0" to 4), core.places)
        model.goBack()
        advanceUntilIdle()
        assertEquals(4, line.offset)
        assertNull(origin.value)
        assertEquals("0" to 4, core.places.last())
    }

    @Test fun aSecondTapDoesNotMoveTheWayBack() = runTest {
        val model = reader()
        line.gate = CompletableDeferred()
        linkTo("1", 4)
        repeat(2) {
            model.follow(text.links(0).single())
            testScheduler.runCurrent()
        }
        line.gate?.complete(Unit)
        advanceUntilIdle()
        assertEquals(0, origin.value)
    }

    @Test fun aFingerOnTheTextKeepsTheWayBack() = runTest {
        val model = reader()
        line.isTaken = true
        linkTo("1", 4)
        model.follow(text.links(0).single())
        advanceUntilIdle()
        assertEquals(0, origin.value)
        model.goBack()
        advanceUntilIdle()
        assertEquals(0, origin.value)
    }

    @Test fun aPlaceThatWasNotSavedIsTriedAgain() = runTest {
        val model = reader()
        origin.value = 4
        line.offset = second
        core.isFull = true
        model.goBack()
        advanceUntilIdle()
        assertEquals(emptyList<Any>(), core.places)
        core.isFull = false
        model.save()
        advanceUntilIdle()
        assertEquals(listOf("0" to 4), core.places)
        model.save()
        advanceUntilIdle()
        assertEquals(1, core.places.size)
    }

    @Test fun theChosenPlaceOfANoteIsSaved() = runTest {
        val model = reader()
        origin.value = 3
        model.goTo(note("n", "1", NoteRange(4u, 7u)))
        advanceUntilIdle()
        assertEquals(second + 4, line.offset)
        assertEquals("1" to 4, core.places.last())
        assertNull(origin.value)
    }

    @Test fun aNoteOnTheLastScreenIsSavedAndNotTheTopOfIt() = runTest {
        val model = reader()
        line.end = 2
        core.isFull = true
        model.goTo(note("n", "2", NoteRange(3u, 5u)))
        advanceUntilIdle()
        core.isFull = false
        // Also when it could be saved only later.
        repeat(2) {
            model.save()
            advanceUntilIdle()
        }
        assertEquals(listOf("2" to 3), core.places)
        line.offset = 1
        model.save()
        advanceUntilIdle()
        assertEquals("0" to 1, core.places.last())
    }

    @Test fun anOlderPlaceThatWasNotSavedDoesNotReplaceANewerOne() = runTest {
        val held = Held()
        val model = reader(io = held)
        fun letGo() {
            testScheduler.runCurrent()
            while (held.waiting.isNotEmpty()) {
                held.waiting.removeFirst().run()
                testScheduler.runCurrent()
            }
        }
        letGo()
        // Two notes on the last screen, so the line is the same.
        line.end = 2
        core.failures = 1
        for (place in listOf(1u, 3u)) {
            model.goTo(note("n", "2", NoteRange(place, 5u)))
            testScheduler.runCurrent()
        }
        letGo()
        model.save()
        letGo()
        assertEquals(listOf("2" to 3), core.places)
    }

    @Test fun aNoteWithoutAPlaceLeadsToItsChapter() = runTest {
        val model = reader()
        model.goTo(note("n", "1", null))
        advanceUntilIdle()
        assertEquals(second, line.offset)
        assertEquals(emptyList<Any>(), core.places)
    }

    @Test fun aNoteInAChapterThatCannotBeReadSavesNoPlace() = runTest {
        val text = ReaderText(unreadable(book(listOf("One"), listOf(""), listOf("Three and more")), 1))
        val model = reader(text)
        model.goTo(note("n", "1", NoteRange(9u, 12u)))
        advanceUntilIdle()
        assertEquals(text.chapters[1].start.toInt(), line.offset)
        assertEquals(emptyList<Any>(), core.places)
    }

    @Test fun aNoteOutsideTheFlowOpensItsChapter() = runTest {
        val model = reader()
        core.entries = listOf(chapter("aux", isPrimary = false))
        line.offset = 4
        model.goTo(note("n", "aux", NoteRange(2u, 5u)))
        advanceUntilIdle()
        assertEquals(listOf(Opening("aux", isBook = false, Opening.Place.Link("aux", 2))), opened)
        // Where the user was, and then where they went.
        assertEquals(listOf("0" to 4, "aux" to 2), core.places)
        assertEquals(4, line.offset)
    }

    @Test fun aNoteStaysInItsChapter() = runTest {
        val model = reader()
        assertNull(model.newNote(TextRange(second - 3, second + 3)))
        val note = model.newNote(TextRange(second + 4, second + 7))!!
        assertEquals(listOf("1", 4u, 7u), listOf(note.entry, note.startOffset, note.endOffset))
    }

    // Opening.

    @Test fun onlyATextThatWasDeletedIsGone() = runTest {
        val library = LibraryModel(FakeSource(core), backgroundScope, StandardTestDispatcher(testScheduler))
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
}
