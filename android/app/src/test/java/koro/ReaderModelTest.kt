package koro

import androidx.compose.runtime.mutableStateOf
import androidx.compose.ui.text.TextRange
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
import org.junit.Test
import uniffi.koro.ReadingPlace
import uniffi.koro.TextTarget

@OptIn(ExperimentalCoroutinesApi::class)
class ReaderModelTest {
    private class Line : ReadingLine {
        var offset = 0
        /** The user drags the text while it is brought to a place. */
        var isTaken = false
        /** Waited for before a place is shown. */
        var gate: CompletableDeferred<Unit>? = null
        override fun current() = offset
        override suspend fun show(offset: Int) {
            gate?.await()
            this.offset = offset
            if (isTaken) throw CancellationException()
        }
    }

    private val core = FakeCore()
    private val line = Line()
    private val left = mutableStateOf<Int?>(null)
    private val origin = mutableStateOf<Int?>(null)
    private val text = ReaderText(book(listOf("One [link] one", "More"), listOf("Two two two"), listOf("Three")))
    private val second = text.chapters[1].start.toInt()

    private suspend fun TestScope.reader(): ReaderModel {
        val main = CoroutineScope(StandardTestDispatcher(testScheduler))
        val library = LibraryModel(FakeSource(core), main, StandardTestDispatcher(testScheduler))
        library.open()
        val model = ReaderModel(library, main, text, line, left, origin, open = {}, browse = {})
        model.show(0)
        return model
    }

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

    @Test fun aNoteStaysInItsChapter() = runTest {
        val model = reader()
        assertNull(model.newNote(TextRange(second - 3, second + 3)))
        val note = model.newNote(TextRange(second + 4, second + 7))!!
        assertEquals(listOf("1", 4u, 7u), listOf(note.entry, note.startOffset, note.endOffset))
    }
}
