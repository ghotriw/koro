package koro

import java.io.IOException
import java.lang.reflect.Proxy
import uniffi.koro.Changes
import uniffi.koro.Folder
import uniffi.koro.KoroLibraryInterface
import uniffi.koro.LibraryObserver
import uniffi.koro.Marker
import uniffi.koro.NewNote
import uniffi.koro.ReadingBlock
import uniffi.koro.ReadingBlockKind
import uniffi.koro.ReadingChapter
import uniffi.koro.ReadingSpan
import uniffi.koro.ReadingText
import uniffi.koro.SpanKind
import uniffi.koro.TextIdentity
import uniffi.koro.TextTarget

private val nothing = Proxy.newProxyInstance(
    KoroLibraryInterface::class.java.classLoader, arrayOf(KoroLibraryInterface::class.java),
) { _, method, _ -> error("${method.name} is not expected") } as KoroLibraryInterface

/** A core that does only what the tests need. */
class FakeCore : KoroLibraryInterface by nothing {
    private var observer: LibraryObserver? = null
    fun changed(changes: Changes) = observer!!.changed(changes)
    /** The chapter and the offset of each saved place. */
    val places = mutableListOf<Pair<String, Int>>()
    val notes = mutableListOf<NewNote>()
    var target: TextTarget? = null
    var isFull = false
    var folderReads = 0

    override fun setObserver(observer: LibraryObserver?) { this.observer = observer }
    override fun folders(): List<Folder> { folderReads += 1; return emptyList() }
    override fun targetAt(id: String, offset: UInt) = target
    override fun addNote(new: NewNote): String { notes += new; return "note" }
    override fun saveReadingPlace(id: String, offset: UInt, text: TextIdentity) {
        // An error of the core asks its library for its text, which is not here.
        if (isFull) throw IOException("No space")
        places += id to offset.toInt()
    }
}

class FakeSource(val core: FakeCore) : LibrarySource {
    override fun open() = core
    override fun startOver() = core
}

fun changes(folders: Set<String> = emptySet(), entries: Set<String> = emptySet(), places: Set<String> = emptySet()) =
    Changes(folders, entries, places, emptySet())

/** A book of chapters named 0, 1, 2, each of paragraphs. A link is written as `[link]`, brackets included in its text. */
fun book(vararg chapters: List<String>): ReadingText {
    val text = StringBuilder()
    val blocks = mutableListOf<ReadingBlock>()
    val shown = chapters.mapIndexed { number, paragraphs ->
        if (number > 0) text.append('\n')
        val start = text.length
        val firstBlock = blocks.size
        paragraphs.forEachIndexed { index, paragraph ->
            if (index > 0) text.append('\n')
            val from = text.length
            text.append(paragraph)
            blocks += ReadingBlock(from.toUInt(), text.length.toUInt(), ReadingBlockKind.Paragraph, 0u, 0u, Marker.None)
        }
        ReadingChapter("$number", "Chapter $number", start.toUInt(), text.length.toUInt(), firstBlock.toUInt(), TextIdentity(1u, "$number"))
    }
    val spans = Regex("""\[.*?]""").findAll(text).map {
        ReadingSpan(it.range.first.toUInt(), it.range.last.toUInt() + 1u, SpanKind.LINK)
    }
    return ReadingText(text.toString(), blocks, spans.toList(), shown)
}
