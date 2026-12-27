package koro

import androidx.compose.runtime.MutableState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.compose.ui.text.TextRange
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.cancelAndJoin
import kotlinx.coroutines.launch
import uniffi.koro.KoroLibraryInterface
import uniffi.koro.NewNote
import uniffi.koro.ReadingChapter
import uniffi.koro.ReadingSpan
import uniffi.koro.TextTarget

/** A text that was read to be shown, and the offset it opens at. */
class OpenedText(val title: String, val text: ReaderText, val images: Map<String, String>, val offset: Int)

/** The text of a book, or of one entry. `left` is where it was when this reader was on the screen before. */
fun openText(library: KoroLibraryInterface, opening: Opening, left: Int?): OpenedText {
    val started = System.nanoTime()
    val title: String
    val folder: String
    val text: ReaderText
    val saved: Int?
    if (opening.isBook) {
        val book = library.folder(opening.id)
        title = book.name
        folder = book.id
        text = ReaderText(library.bookText(book.id))
        saved = book.readingPlace?.let { text.offset(it.entry, it.offset.toInt()) }
    } else {
        val entry = library.entry(opening.id)
        library.setLastEntry(entry.id)
        title = entry.title
        folder = entry.folder
        text = ReaderText(library.entryText(entry.id))
        saved = entry.place?.toInt()
    }
    val offset = left ?: when (val place = opening.place) {
        Opening.Place.Saved -> saved
        is Opening.Place.Chapter ->
            text.offset(place.entry, place.anchor?.let { library.anchorOffset(place.entry, it).toInt() } ?: 0)
        is Opening.Place.Link -> text.offset(place.entry, place.offset)
    }
    log("opened ${text.text.length} characters, ${text.blocks.size} blocks", started)
    return OpenedText(title, text, library.resources(folder), (offset ?: 0).coerceIn(0, text.text.length))
}

/** The line at the top of the screen, where the user reads. */
interface ReadingLine {
    /** The offset it starts at. */
    fun current(): Int
    /** Brings the line of an offset there. A finger that takes the text cancels it. */
    suspend fun show(offset: Int)
}

/**
 * An open text: where the user is in it, and what they do there. The place is saved only once they read on, unless they
 * chose it.
 *
 * `left` is where this reader is opened again, and `origin` where the user was before they followed a link. Both outlive the
 * process. `open` shows another text, and `browse` an address.
 */
class ReaderModel(
    private val library: LibraryModel,
    private val scope: CoroutineScope,
    private val text: ReaderText,
    private val line: ReadingLine,
    private val left: MutableState<Int?>,
    private val origin: MutableState<Int?>,
    private val open: (Opening) -> Unit,
    private val browse: (String) -> Unit,
) {
    /** The text of a note reference the user tapped. */
    var note by mutableStateOf<TextTarget.Note?>(null)

    /** What was saved, or shown without being saved; none while a place is being shown. */
    private var known: Int? = null
    /** Saving failed, so it is tried again at the next occasion. */
    private var isUnsaved = false
    private var moving: Job? = null

    // The place.

    /** Saves the place if the user has read on. */
    fun save() {
        val now = line.current()
        if (known == null || known == now && !isUnsaved) return
        store(now)
    }

    private fun store(now: Int) {
        left.value = now
        val (chapter, inside) = text.place(now) ?: return
        val identity = chapter.text ?: return
        known = now
        isUnsaved = false
        library.change(failed = { if (known == now) isUnsaved = true }) {
            it.saveReadingPlace(chapter.entry, inside.toUInt(), identity)
        }
    }

    /** Shows a place without saving it. */
    suspend fun show(offset: Int) {
        known = null
        isUnsaved = false
        try {
            line.show(offset)
        } finally {
            // The user can take the text away before it is there.
            val now = line.current()
            known = now
            left.value = now
        }
    }

    // What the user does.

    /** One move at a time: the last one they chose. */
    private fun move(work: suspend () -> Unit) {
        val before = moving
        moving = scope.launch {
            before?.cancelAndJoin()
            work()
        }
    }

    private suspend fun go(offset: Int, saves: Boolean) {
        save()
        show(offset)
        if (saves) store(line.current())
        // Only now: a finger can have ended it before.
        origin.value = null
    }

    /** The start of a chapter is saved only once they read on. */
    fun goTo(chapter: ReadingChapter) = move { go(text.startOf(chapter), saves = false) }

    /** Back to where they were before they followed a link. */
    fun goBack() {
        val before = origin.value ?: return
        move { go(before, saves = true) }
    }

    fun follow(link: ReadingSpan) {
        // A second tap on the link would take its target for the place the user came from.
        if (moving?.isActive == true) return
        val (from, inside) = text.place(link.start.toInt()) ?: return
        move {
            library.attempt {
                when (val target = library.ask { it.targetAt(from.entry, inside.toUInt()) }) {
                    is TextTarget.Url -> browse(target.v1)
                    is TextTarget.Note -> note = target
                    is TextTarget.Place -> follow(target.v1.entry, target.v1.offset.toInt())
                    null -> {}
                }
            }
        }
    }

    /** It can be an accident, so there is a way back. */
    private suspend fun follow(entry: String, offset: Int) {
        val here = text.offset(entry, offset)
        if (here == null) {
            // From the flow of the book to a chapter outside it, or back.
            val onward = library.ask {
                val found = it.entry(entry)
                Opening.of(found, it.folder(found.folder), Opening.Place.Link(entry, offset))
            }
            save()
            open(onward)
            return
        }
        save()
        val before = line.current()
        try {
            show(here)
        } finally {
            origin.value = before
        }
    }

    /** What would be noted of a selection; none when it goes over the end of a chapter, which a note belongs to. */
    fun newNote(selection: TextRange): NewNote? {
        val (chapter, start) = text.place(selection.min) ?: return null
        if (selection.max > chapter.end.toInt()) return null
        val end = selection.max - chapter.start.toInt()
        return NewNote(chapter.entry, chapter.text ?: return null, start.toUInt(), end.toUInt(), "")
    }

    fun add(note: NewNote) = library.change { it.addNote(note) }
}
