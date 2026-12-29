package koro

import kotlinx.coroutines.test.StandardTestDispatcher
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import uniffi.koro.NoteSection
import uniffi.koro.TextRange

class NotesTest {
    @Test fun aFreshEditorRestoresTheOriginalAndTheWritingUntilDone() = runTest {
        val dir = kotlin.io.path.createTempDirectory().toFile()
        val dispatcher = StandardTestDispatcher(testScheduler)
        try {
            for (name in listOf("note", "entry")) {
                val file = java.io.File(dir, name)
                fun editor(): Writing {
                    val model = library(FakeCore(), backgroundScope, dispatcher)
                    return Writing(DraftFile(file), model, backgroundScope, dispatcher).also {
                        it.start { Draft("Original", "Old") }
                        testScheduler.runCurrent()
                    }
                }
                val first = editor()
                val draft = first.value!!.copy(text = "🌱".repeat(1000000), title = "New", recording = "content://file", tempo = 1.25)
                first.update(draft.copy(text = "Earlier"))
                first.update(draft)
                first.stop()
                testScheduler.runCurrent()
                val restored = editor()
                assertEquals(draft, restored.value)
                restored.drop()
                restored.stop()
                testScheduler.runCurrent()
                assertTrue(!file.exists())
            }
        } finally { dir.deleteRecursively() }
    }

    /** As a phone leaves it that goes out in the middle. The entry can still be edited. */
    @Test fun aDamagedDraftIsGivenUp() = runTest {
        val file = kotlin.io.path.createTempFile().toFile()
        val dispatcher = StandardTestDispatcher(testScheduler)
        val whole = file.also { DraftFile(it).write(Draft("Original", "Old", "Mine").asNew()) }.readBytes()
        for (bytes in listOf(byteArrayOf(), whole.copyOf(20), whole.copyOf(whole.size - 3), byteArrayOf(-1, -1, -1, -1), byteArrayOf(127, 0, 0, 0))) {
            file.writeBytes(bytes)
            val model = library(FakeCore(), backgroundScope, dispatcher)
            val writing = Writing(DraftFile(file), model, backgroundScope, dispatcher)
            writing.start { Draft("Original", "Old") }
            testScheduler.runCurrent()
            assertEquals(Draft("Original", "Old") to false, writing.value to writing.failed)
            assertTrue(model.problem!!.startsWith("What was written before is damaged"))
            writing.stop()
        }
        file.delete()
    }

    @Test fun allNotesIncludeTheBookAndOpenEvenAfterTheQuoteIsGone() {
        val note = note("a", "0", null)
        val section = NoteSection("0", chapter("0"), "Book", listOf(note))
        assertEquals("Book — Chapter 0\n\nQuote a", copied(listOf(section), true, all = true))
        assertEquals(Opening.Place.Chapter("0", null), section.opening(note)?.place)
        assertEquals(Opening.Place.Saved, section.copy(book = null).opening(note)?.place)
        assertNull(section.copy(entry = null).opening(note))
    }

    @Test fun readerSizeAppliesToHeadingsAndBody() {
        val style = ReaderStyle(Typeface.Monospace, 24, 125)
        assertEquals(24, style.size(null))
        assertEquals(34, style.size(1))
        assertEquals(24, style.size(6))
    }

    @Test fun replacingOnlyWritesChangedFields() {
        val current = Draft("Another", "Now")
        val base = Draft("First", "Then")
        assertEquals(current.copy(text = "Mine"), base.copy(text = "Mine").replace(current))
        assertEquals(current.copy(title = "Mine"), base.copy(title = "Mine").replace(current))
    }

    @Test fun allAreCopiedUnderTheirChapters() {
        val range = TextRange(1u, 2u)
        val sections = listOf("0" to listOf(note("a", "0", range), note("b", "0", range, "Mine")), "2" to listOf(note("d", "2", null)))
            .map { (id, notes) -> NoteSection(id, chapter(id), "Book", notes) }
        assertEquals(
            "Chapter 0\n\nQuote a\n\nQuote b\n\nMine\n\n\nChapter 2\n\nQuote d",
            copied(sections, isBook = true),
        )
    }
}
