package koro

import androidx.compose.ui.text.TextRange
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import uniffi.koro.ReadingBlockKind
import uniffi.koro.TextIdentity
import uniffi.koro.TextRange as NoteRange

class ReaderTextTest {
    @Test fun stylePreviewKeepsWholeCharactersAndHasTextAtTheEnd() {
        assertEquals("📖 book", styleSample("A 📖 book", 3))
        assertEquals("Last line", styleSample("Last line", 9))
        val long = "a".repeat(1023)
        assertEquals(long, styleSample(long + "📖", 0))
    }

    @Test fun aLongParagraphIsShownInPiecesThatEndWithSentences() {
        val long = "A sentence of some words. ".repeat(1000) + "[link]"
        val text = ReaderText(book(listOf("Before.", long)))
        assertEquals("Before." + long, text.blocks.joinToString("") { text.text.substring(it.start.toInt(), it.end.toInt()) })
        assertTrue(text.blocks.size > 5)
        for (piece in text.blocks.drop(1).dropLast(1)) {
            assertTrue(piece.end - piece.start < 6000u)
            assertTrue(text.text.substring(0, piece.end.toInt()).endsWith(". "))
        }
        assertEquals(1, text.links(text.blocks.lastIndex).size)
        assertEquals(0, text.links(1).size)
    }

    @Test fun everyOffsetIsInItsBlock() {
        val text = ReaderText(book(listOf("One", "Two"), listOf("Three")))
        assertEquals(listOf(0, 0, 0, 0, 1, 1, 1, 1, 2), (0..8).map(text::blockAt))
        assertEquals("1" to 2, text.place(10)?.let { (chapter, inside) -> chapter.entry to inside })
        assertEquals(10, text.offset("1", 2))
        assertEquals(null, text.offset("other", 0))
    }

    @Test fun thePictureBeforeAPlaceIsShownWithIt() {
        val source = book(listOf("One", "Two"))
        val picture = source.blocks[1].copy(end = source.blocks[1].start, kind = ReadingBlockKind.Image("a.png", null))
        val text = ReaderText(source.copy(blocks = listOf(source.blocks[0], picture, source.blocks[1])))
        assertEquals(1, text.firstBlockAt(source.blocks[1].start.toInt()))
    }

    @Test fun aChapterWithNothingInItBeginsWhereTheNextOneDoes() {
        val text = ReaderText(book(listOf("One", "Two"), emptyList(), listOf("Three"), emptyList()))
        assertEquals("Three", text.text.substring(text.startOf(text.chapters[1])).trim())
        assertEquals(text.startOf(text.chapters[2]), text.offset("1", 0))
        // Nothing comes after the last one.
        assertEquals(text.text.length, text.startOf(text.chapters[3]))
    }

    @Test fun aPlaceInAChapterThatCannotBeReadStaysInIt() {
        val text = ReaderText(unreadable(book(listOf("One"), listOf(""), listOf("Three and more")), 1))
        assertEquals(text.chapters[1].start.toInt(), text.offset("1", 9))
        assertEquals("1", text.chapterAt(text.offset("1", 9)!!)?.entry)
    }

    @Test fun theNotesOfChaptersThatAreReadHaveAPlace() {
        val text = ReaderText(unreadable(book(listOf("One"), listOf(""), listOf("Three and more")), 1))
        val start = text.chapters[2].start.toInt()
        val notes = listOf(
            note("a", "2", NoteRange(0u, 5u)), note("b", "1", NoteRange(3u, 6u)), note("c", "0", null),
            note("d", "0", NoteRange(0u, 2u)).copy(text = TextIdentity(1u, "edited")), note("e", "aux", NoteRange(0u, 1u)),
        )
        assertEquals(listOf(TextRange(start, start + 5)), text.places(notes))
    }

    @Test fun noTwoLinksOfAParagraphHaveOneName() {
        val text = ReaderText(book(listOf("[here] [here] [here (2)] [there]")))
        val names = text.linkNames(0).map { it.first }
        assertEquals(4, names.toSet().size)
        assertEquals("[here]", names[0])
        assertEquals("[there]", names[3])
    }

    @Test fun aSpaceMeansTheWordBeforeIt() {
        val text = ReaderText(book(listOf("One two")))
        for (offset in 0..3) assertEquals(3, text.wordAt(offset).max)
        assertEquals(4, text.wordAt(5).min)
    }
}
