package koro

import java.io.IOException
import java.lang.reflect.Proxy
import kotlin.coroutines.CoroutineContext
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.Runnable
import uniffi.koro.AudioSource
import uniffi.koro.AudioState
import uniffi.koro.Changes
import uniffi.koro.ContentKind
import uniffi.koro.Contents
import uniffi.koro.Entry
import uniffi.koro.EntryNote
import uniffi.koro.Folder
import uniffi.koro.FolderKind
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
import uniffi.koro.TextRange
import uniffi.koro.TextTarget

private val nothing = Proxy.newProxyInstance(
    KoroLibraryInterface::class.java.classLoader, arrayOf(KoroLibraryInterface::class.java),
) { _, method, _ -> error("${method.name} is not expected") } as KoroLibraryInterface

/** Calls to the core that wait until they are let go. */
class Held : CoroutineDispatcher() {
    val waiting = ArrayDeque<Runnable>()
    override fun dispatch(context: CoroutineContext, block: Runnable) { waiting += block }
}

/** A core that does only what the tests need. */
class FakeCore : KoroLibraryInterface by nothing {
    private var observer: LibraryObserver? = null
    fun changed(changes: Changes) = observer!!.changed(changes)
    /** The chapter and the offset of each saved place. */
    val places = mutableListOf<Pair<String, Int>>()
    val notes = mutableListOf<NewNote>()
    var target: TextTarget? = null
    var isFull = false
    /** How many of the next places are not saved. */
    var failures = 0
    var folderReads = 0
    var folderNotes = listOf<EntryNote>()
    var entries = listOf<Entry>()
    var text = book(listOf("Text"))
    /** Why a text cannot be read. */
    var unreadable: Exception? = null

    override fun setObserver(observer: LibraryObserver?) { this.observer = observer }
    override fun folders(): List<Folder> { folderReads += 1; return emptyList() }
    override fun targetAt(id: String, offset: UInt) = target
    override fun entries(folder: String) = entries
    override fun entry(id: String) = entries.first { it.id == id }
    override fun folder(id: String) = folder
    override fun bookText(book: String): ReadingText { unreadable?.let { throw it }; return text }
    override fun resources(book: String) = emptyMap<String, String>()
    override fun folderNotes(folder: String) = folderNotes
    override fun addNote(new: NewNote): String { notes += new; return "note" }
    override fun saveReadingPlace(id: String, offset: UInt, text: TextIdentity) {
        // An error of the core asks its library for its text, which is not here.
        if (failures > 0) {
            failures -= 1
            throw IOException("Not now")
        }
        if (isFull) throw IOException("No space")
        places += id to offset.toInt()
    }
}

class FakeSource(val core: FakeCore) : LibrarySource {
    override fun open() = core
    override fun startOver() = core
}

/** The text with a chapter that cannot be read. */
fun unreadable(book: ReadingText, chapter: Int): ReadingText {
    val broken = book.chapters[chapter]
    val blocks = book.blocks.toMutableList()
    blocks[broken.firstBlock.toInt()] = blocks[broken.firstBlock.toInt()].copy(kind = ReadingBlockKind.Unreadable)
    return book.copy(blocks = blocks, chapters = book.chapters.map { if (it == broken) it.copy(text = null) else it })
}

private val folder = Folder(
    "book", null, "Book", "book.fill", FolderKind.BOOK, true, 0, null, true, emptyList(), null, null,
    Contents(0u, 0u, 4u), 0uL, 4u, 0, null, null, null,
)

/** A chapter of the book. An auxiliary one is not in its flow. */
fun chapter(id: String, isPrimary: Boolean = true) = Entry(
    id, "book", "Chapter $id", ContentKind.DOCUMENT, isPrimary, 0, null, "", TextIdentity(1u, id), 10u, null,
    AudioState.None, null, null, null, AudioSource.FILE,
)

fun note(id: String, entry: String, range: TextRange?, comment: String = "") = EntryNote(id, entry, "Quote $id", comment, range, 0)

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
