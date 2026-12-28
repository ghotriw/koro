package koro

import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.layout.LayoutCoordinates
import androidx.compose.ui.text.AnnotatedString
import androidx.compose.ui.text.SpanStyle
import androidx.compose.ui.text.TextLayoutResult
import androidx.compose.ui.text.TextRange
import androidx.compose.ui.text.font.FontStyle
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.BaselineShift
import androidx.compose.ui.unit.em
import java.text.BreakIterator
import uniffi.koro.EntryNote
import uniffi.koro.Marker
import uniffi.koro.ReadingBlock
import uniffi.koro.ReadingChapter
import uniffi.koro.ReadingSpan
import uniffi.koro.ReadingText
import uniffi.koro.SpanKind

/** How the text of a block is laid out, and where. `top` is the space above it in its item of the list. */
class ShownBlock(val layout: TextLayoutResult, val top: Int) {
    var coordinates: LayoutCoordinates? = null
}

/** The text of an open reader. All offsets are in the whole text, unless a name says otherwise. */
class ReaderText(private val source: ReadingText) {
    val text: String = source.text
    /** Those of the core, with the longest in pieces: a paragraph is laid out whole, and a million characters take seconds. */
    val blocks: List<ReadingBlock>
    /** The pieces of a paragraph that go on in the next one, and where the paragraph starts. */
    private val unfinished = HashSet<Int>()
    private val paragraphStarts = HashMap<Int, Int>()
    val chapters: List<ReadingChapter> = source.chapters

    /** What is selected, across any number of blocks. */
    var selection by mutableStateOf<TextRange?>(null)

    /** The word that is spoken, or where the sound rests. */
    var spoken by mutableStateOf<TextRange?>(null)

    /** Where the notes are, drawn underlined. */
    var noted by mutableStateOf(listOf<TextRange>())

    /** The blocks on the screen, by their index. Only those: a book has tens of thousands. */
    val shown = HashMap<Int, ShownBlock>()

    /** Grows when a picture on the screen gets another height, which moves what is below it. */
    var pictureChanges by mutableIntStateOf(0)

    init {
        blocks = ArrayList(source.blocks.size)
        for (block in source.blocks) {
            var rest = block
            val start = block.start.toInt()
            while ((rest.end - rest.start).toInt() > LONG) {
                val end = pieceEnd(rest.start.toInt() + PIECE).toUInt()
                unfinished += blocks.size
                blocks += rest.copy(end = end)
                rest = rest.copy(start = end, marker = Marker.None)
                paragraphStarts[blocks.size] = start
            }
            blocks += rest
        }
    }

    fun isUnfinished(index: Int): Boolean = index in unfinished

    /** The end of a sentence soon after the offset, or of a word, or the offset. */
    private fun pieceEnd(offset: Int): Int {
        val near = offset until offset + PIECE / 2
        val sentence = near.find { text[it].isWhitespace() && text[it - 1] in ".!?…”»\"" }
        val end = sentence ?: near.find { text[it].isWhitespace() }
        return if (end != null) end + 1 else if (text[offset].isLowSurrogate()) offset + 1 else offset
    }

    /** The last block that starts at or before the offset. */
    fun blockAt(offset: Int): Int = last(blocks.size) { blocks[it].start.toInt() <= offset }

    /** Where to open a place: at the start of a block also the images before its text, which are at the same offset. */
    fun firstBlockAt(offset: Int): Int {
        var index = blockAt(offset).coerceAtLeast(0)
        while (index > 0 && blocks[index - 1].start.toInt() == offset) index -= 1
        return index
    }

    fun chapterAt(offset: Int): ReadingChapter? =
        chapters.getOrNull(last(chapters.size) { chapters[it].start.toInt() <= offset })

    /** The place in its chapter; none where no chapter can be read. */
    fun place(offset: Int): Pair<ReadingChapter, Int>? {
        val chapter = chapterAt(offset)?.takeIf { it.text != null } ?: return null
        return chapter to (offset - chapter.start.toInt()).coerceIn(0, (chapter.end - chapter.start).toInt())
    }

    /** Never outside the chapter: one that cannot be read has no text, but its notes keep their places. */
    fun offset(entry: String, place: Int): Int? = chapters.find { it.entry == entry }?.let {
        val inside = place.coerceAtMost((it.end - it.start).toInt())
        if (inside == 0) startOf(it) else it.start.toInt() + inside
    }

    /** The places of notes. Not in a chapter that cannot be read, nor in the text as it was before an edit. */
    fun places(notes: List<EntryNote>): List<TextRange> {
        val byEntry = chapters.associateBy { it.entry }
        return notes.mapNotNull { note ->
            val chapter = byEntry[note.entry]?.takeIf { it.text == note.text } ?: return@mapNotNull null
            val range = note.range ?: return@mapNotNull null
            TextRange((chapter.start + range.start).toInt(), (chapter.start + range.end).toInt())
        }
    }

    /** Where a chapter begins on the screen. One with nothing in it begins where the next one does. */
    fun startOf(chapter: ReadingChapter): Int =
        (blocks.getOrNull(last(blocks.size) { blocks[it].start < chapter.start } + 1)?.start ?: chapter.start).toInt()

    /** The text of a block with its styles. */
    fun styled(index: Int, link: Color): AnnotatedString {
        val block = blocks[index]
        val (start, end) = block.start.toInt() to block.end.toInt()
        val builder = AnnotatedString.Builder(text.substring(start, end))
        for (span in spans(index)) {
            val style = when (span.kind) {
                SpanKind.STRONG -> SpanStyle(fontWeight = FontWeight.Bold)
                SpanKind.EMPHASIS -> SpanStyle(fontStyle = FontStyle.Italic)
                SpanKind.STRONG_EMPHASIS -> SpanStyle(fontWeight = FontWeight.Bold, fontStyle = FontStyle.Italic)
                SpanKind.LINK -> SpanStyle(color = link)
                SpanKind.NOTE_REFERENCE -> SpanStyle(color = link, fontSize = 0.7.em, baselineShift = BaselineShift.Superscript)
            }
            builder.addStyle(style, maxOf(span.start.toInt(), start) - start, minOf(span.end.toInt(), end) - start)
        }
        return builder.toAnnotatedString()
    }

    /** The links and the note references of a block. */
    fun links(index: Int): List<ReadingSpan> =
        spans(index).filter { it.kind == SpanKind.LINK || it.kind == SpanKind.NOTE_REFERENCE }

    /** What a screen reader calls the links of a block. It tells its actions apart by their names, so no two are the same. */
    fun linkNames(index: Int): List<Pair<String, ReadingSpan>> {
        val used = HashSet<String>()
        return links(index).map { link ->
            val shown = text.substring(link.start.toInt(), link.end.toInt())
            var name = shown
            var number = 2
            while (!used.add(name)) name = "$shown (${number++})"
            name to link
        }
    }

    private fun spans(index: Int): List<ReadingSpan> {
        val (start, end) = blocks[index].start to blocks[index].end
        // Of a piece, also those that begin in an earlier one.
        val from = paragraphStarts[index] ?: start.toInt()
        val first = last(source.spans.size) { source.spans[it].start.toInt() < from } + 1
        val found = ArrayList<ReadingSpan>()
        for (next in first until source.spans.size) {
            val span = source.spans[next]
            if (span.start >= end) break
            if (span.end > start) found += span
        }
        return found
    }

    /** The word at the offset, or the character there. */
    fun wordAt(offset: Int): TextRange {
        val block = blocks[blockAt(offset)]
        val (start, end) = block.start.toInt() to block.end.toInt()
        if (start == end) return TextRange(start)
        val words = BreakIterator.getWordInstance()
        words.setText(text.substring(start, end))
        var inside = (offset - start).coerceIn(0, end - start - 1)
        // Between two words the one before is meant.
        if (inside > 0 && text[start + inside].isWhitespace()) inside -= 1
        val next = words.following(inside)
        return TextRange(start + words.previous(), start + next)
    }

    private companion object {
        const val PIECE = 3000
        const val LONG = 2 * PIECE
    }

    private inline fun last(count: Int, matches: (Int) -> Boolean): Int {
        var low = 0
        var high = count
        while (low < high) {
            val middle = (low + high) ushr 1
            if (matches(middle)) low = middle + 1 else high = middle
        }
        return low - 1
    }
}
