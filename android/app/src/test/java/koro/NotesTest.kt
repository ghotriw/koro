package koro

import androidx.compose.runtime.saveable.SaverScope
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertSame
import org.junit.Assert.assertTrue
import org.junit.Test
import uniffi.koro.TextRange

class NotesTest {
    private val core = FakeCore().apply {
        entries = listOf(chapter("0"), chapter("1"), chapter("aux", isPrimary = false), chapter("2"))
        folderNotes = listOf(
            note("d", "2", null), note("a", "0", TextRange(1u, 2u)), note("b", "0", TextRange(5u, 6u), "Mine"),
            note("c", "aux", TextRange(0u, 1u)),
        )
    }

    @Test fun theNotesOfABookAreInReadingOrder() {
        val chapters = loadNotes(core, "book", isBook = true)
        assertEquals(listOf("0", "aux", "2"), chapters.map { it.entry })
        assertEquals(listOf("a", "b", "c", "d"), chapters.flatMap { it.notes }.map { it.id })
    }

    private fun saved(draft: Draft) = with(Draft.Saver) { SaverScope { true }.save(draft)!! }

    @Test fun aLongDraftOutlivesTheScreenButIsNotGivenToAndroid() {
        val draft = Draft("n", "", "x".repeat(2_000_000))
        val saved = saved(draft)
        assertTrue(saved.toString().length < 100)
        assertSame(draft, Draft.Saver.restore(saved))
    }

    @Test fun aShortDraftOutlivesTheProcess() {
        val saved = saved(Draft("n", "Before", "Before and after"))
        Draft.drop("n")
        val restored = Draft.Saver.restore(saved)!!
        assertEquals(listOf("Before", "Before and after"), listOf(restored.started, restored.text.text))
    }

    @Test fun aDraftThatIsDoneIsNotKept() {
        val saved = saved(Draft("n", "", "x".repeat(2_000_000)))
        Draft.drop("n")
        assertNull(Draft.Saver.restore(saved))
    }

    @Test fun allAreCopiedUnderTheirChapters() {
        assertEquals(
            "Chapter 0\n\nQuote a\n\nQuote b\n\nMine\n\n\nChapter aux\n\nQuote c\n\n\nChapter 2\n\nQuote d",
            copied(loadNotes(core, "book", isBook = true), isBook = true),
        )
    }
}
