package koro

import java.io.IOException
import java.lang.reflect.Proxy
import kotlin.coroutines.CoroutineContext
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Runnable
import uniffi.koro.AudioState
import uniffi.koro.Changes
import uniffi.koro.ContentKind
import uniffi.koro.Entry
import uniffi.koro.EntryNote
import uniffi.koro.Folder
import uniffi.koro.KoroLibraryInterface
import uniffi.koro.KoroPlayerInterface
import uniffi.koro.LibraryObserver
import uniffi.koro.Marker
import uniffi.koro.NewNote
import uniffi.koro.OpenText
import uniffi.koro.OpeningPlace
import uniffi.koro.PlayerAnswer
import uniffi.koro.PlayerCommand
import uniffi.koro.PlayerEvent
import uniffi.koro.PlayerShown
import uniffi.koro.PlayerState
import uniffi.koro.ReaderEvent
import uniffi.koro.ReadingBlock
import uniffi.koro.ReadingBlockKind
import uniffi.koro.ReadingChapter
import uniffi.koro.ReadingPlace
import uniffi.koro.ReadingSpan
import uniffi.koro.ReadingText
import uniffi.koro.ShownReader
import uniffi.koro.SoundReport
import uniffi.koro.Speech
import uniffi.koro.SpeechSound
import uniffi.koro.SpanKind
import uniffi.koro.SpokenWord
import uniffi.koro.TextIdentity
import uniffi.koro.TextPlace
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
    val notes = mutableListOf<NewNote>()
    var target: TextTarget? = null
    var folderReads = 0
    var folders = listOf<Folder>()
    var entries = listOf<Entry>()
    var text = book(listOf("Text"))
    var saved: ReadingPlace? = null
    /** Why a text cannot be read. */
    var unreadable: Exception? = null

    override fun setObserver(observer: LibraryObserver?) { this.observer = observer }
    override fun folders(): List<Folder> { folderReads += 1; return folders }
    override fun targetAt(id: String, offset: UInt) = target
    override fun entries(folder: String) = entries
    override fun entry(id: String) = entries.first { it.id == id }
    override fun openBook(id: String, place: OpeningPlace): OpenText {
        unreadable?.let { throw it }
        return OpenText("Book", id, null, text, saved, emptyMap())
    }
    val imported = mutableListOf<String>()
    override fun addTextFile(folder: String, file: String, name: String): String {
        imported += name
        return name
    }
    override fun addNote(new: NewNote): String { notes += new; return "note" }
}

/** A player that answers as the test says. */
class FakePlayer : KoroPlayerInterface {
    val events = mutableListOf<PlayerEvent>()
    /** What the readers did after they opened. */
    val read get() = events.mapNotNull { (it as? PlayerEvent.Reader)?.event }.filter { it !is ReaderEvent.Opened }
    var answer: (PlayerEvent) -> PlayerAnswer = { PlayerAnswer(emptyList(), null, false, false) }
    /** An error of the core asks its library for its text, which is not here. */
    var failure: IOException? = null
    var stored = 0
    override fun handle(event: PlayerEvent): PlayerAnswer { events += event; return answer(event) }
    override fun store() { stored += 1; failure?.let { throw it } }
    override fun make(number: ULong) = Unit
    override fun take(number: ULong, from: ULong?, count: UInt) = SpeechSound.NotYet
    override fun unloadModel() = true
}

class FakeSound : SoundOutput {
    override var report: (ULong, SoundReport) -> Unit = { _, _ -> }
    override var settle: (() -> Unit) -> Unit = {}
    override var happened: (PlayerEvent) -> Unit = {}
    override var isWanted = false
    val commands = mutableListOf<PlayerCommand>()
    override fun carryOut(command: PlayerCommand, core: KoroPlayerInterface) { commands += command }
}

class FakeSettings(override var rate: Double? = null, override var showsRemainingTime: Boolean = false, override var voice: Speech? = null) : PlayerSettings

class FakeSource(val core: FakeCore, val player: FakePlayer = FakePlayer()) : LibrarySource {
    override fun open() = Core(core, player)
    override fun startOver() = open()
}

fun library(
    core: FakeCore, scope: CoroutineScope, io: CoroutineDispatcher, player: FakePlayer = FakePlayer(), sound: SoundOutput = FakeSound(),
    settings: PlayerSettings = FakeSettings(), awake: Awake? = null,
) = LibraryModel(FakeSource(core, player), sound, settings, scope, io, awake)

class FakeAwake : Awake {
    var isHeld = false
    override fun hold() { isHeld = true }
    override fun letGo() { isHeld = false }
}

fun shown(entry: String?, vararg readers: ShownReader, word: SpokenWord? = null, isWanted: Boolean = true) = PlayerShown(
    if (isWanted) PlayerState.Playing else PlayerState.Paused, entry, "", "book", true, isWanted, false, true, 0.0, 10.0, 0.0, 1.0, word, true, true, true,
    false, null, null, readers.toList(),
)

fun placeIn(entry: String, offset: Int) = TextPlace(entry, offset.toUInt(), TextIdentity(1u, entry))

/** The text with a chapter that cannot be read. */
fun unreadable(book: ReadingText, chapter: Int): ReadingText {
    val broken = book.chapters[chapter]
    val blocks = book.blocks.toMutableList()
    blocks[broken.firstBlock.toInt()] = blocks[broken.firstBlock.toInt()].copy(kind = ReadingBlockKind.Unreadable)
    return book.copy(blocks = blocks, chapters = book.chapters.map { if (it == broken) it.copy(text = null) else it })
}

/** A chapter of the book. An auxiliary one is not in its flow. */
fun chapter(id: String, isPrimary: Boolean = true) = Entry(
    id, "book", "Chapter $id", ContentKind.DOCUMENT, isPrimary, isPrimary, 0, null, "", TextIdentity(1u, id), 10u, null,
    AudioState.None, null, null, null,
)

fun note(id: String, entry: String, range: TextRange?, comment: String = "") =
    EntryNote(id, entry, "Quote $id", comment, range, TextIdentity(1u, entry), 0)

fun changes(folders: Set<String> = emptySet(), folderPlaces: Set<String> = emptySet(), entries: Set<String> = emptySet(), places: Set<String> = emptySet()) =
    Changes(folders, folderPlaces, entries, places, emptySet(), emptySet(), false)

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
