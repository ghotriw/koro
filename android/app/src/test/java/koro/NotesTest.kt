package koro

import androidx.compose.runtime.saveable.SaverScope
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertSame
import org.junit.Assert.assertTrue
import org.junit.Test
import uniffi.koro.NoteSection
import uniffi.koro.TextRange

class NotesTest {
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
        val range = TextRange(1u, 2u)
        val sections = listOf("0" to listOf(note("a", "0", range), note("b", "0", range, "Mine")), "2" to listOf(note("d", "2", null)))
            .map { (id, notes) -> NoteSection(id, chapter(id), "Book", notes) }
        assertEquals(
            "Chapter 0\n\nQuote a\n\nQuote b\n\nMine\n\n\nChapter 2\n\nQuote d",
            copied(sections, isBook = true),
        )
    }
}
