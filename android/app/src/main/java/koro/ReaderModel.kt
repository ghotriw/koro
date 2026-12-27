package koro

import androidx.compose.runtime.MutableState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.compose.ui.text.TextRange
import java.io.IOException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.cancelAndJoin
import kotlinx.coroutines.launch
import uniffi.koro.EntryNote
import uniffi.koro.Folder
import uniffi.koro.FolderKind
import uniffi.koro.KoroLibraryInterface
import uniffi.koro.LibraryException
import uniffi.koro.NewNote
import uniffi.koro.ReadingChapter
import uniffi.koro.ReadingSpan
import uniffi.koro.TextTarget

/** A text that was read to be shown, and the offset it opens at. `book` is the one it is a part of, also when it is a chapter
 * that is read on its own. */
class OpenedText(val title: String, val book: String?, val text: ReaderText, val images: Map<String, String>, val offset: Int)

/** The text of a book, or of one entry. `left` is where it was when this reader was on the screen before. */
fun openText(library: KoroLibraryInterface, opening: Opening, left: Int?): OpenedText {
    val started = System.nanoTime()
    val title: String
    val folder: Folder
    val text: ReaderText
    val saved: Int?
    if (opening.isBook) {
        folder = library.folder(opening.id)
        title = folder.name
        text = ReaderText(library.bookText(folder.id))
        saved = folder.readingPlace?.let { text.offset(it.entry, it.offset.toInt()) }
    } else {
        val entry = library.entry(opening.id)
        library.setLastEntry(entry.id)
        title = entry.title
        folder = library.folder(entry.folder)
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
    val book = folder.id.takeIf { folder.kind == FolderKind.BOOK }
    return OpenedText(title, book, text, library.resources(folder.id), (offset ?: 0).coerceIn(0, text.text.length))
}

/** What came of opening a text. */
sealed interface Opened {
    class Shown(val text: OpenedText) : Opened
    /** The core says that it was deleted. Only then is there nothing to stay for. */
    data object Gone : Opened
    /** It is still there, and can be tried again. */
    class Failed(val reason: String) : Opened
}

/** After every change that was asked for before: the last one can be the place of this text. */
suspend fun LibraryModel.open(opening: Opening, left: Int?): Opened = try {
    Opened.Shown(askInOrder { openText(it, opening, left) })
} catch (_: LibraryException.EntryDeleted) {
    Opened.Gone
} catch (_: LibraryException.FolderDeleted) {
    Opened.Gone
} catch (error: LibraryException) {
    Opened.Failed(error.toString())
} catch (error: IOException) {
    Opened.Failed(error.message ?: error.toString())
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

    /** The line that was there when a place was saved, or shown without being saved; none while a place is being shown. */
    private var known: Int? = null
    /** The place that could not be saved, so it is tried again at the next occasion. */
    private var unsaved: Int? = null
    /** Grows with each place. One that could not be saved is of no interest once there is another. */
    private var places = 0
    private var moving: Job? = null

    // The place.

    /** Saves the place if the user has read on. */
    fun save() {
        val now = line.current()
        if (known == null) return
        if (known != now) store(now) else unsaved?.let(::store)
    }

    /** The end of a text does not come up to the reading line, so a place the user chose there is not the one at the line. */
    private fun store(place: Int) {
        val now = line.current()
        left.value = now
        val (chapter, inside) = text.place(place) ?: return
        val identity = chapter.text ?: return
        known = now
        unsaved = null
        places += 1
        val number = places
        library.change(failed = { if (number == places) unsaved = place }) {
            it.saveReadingPlace(chapter.entry, inside.toUInt(), identity)
        }
    }

    /** Shows a place without saving it. */
    suspend fun show(offset: Int) {
        known = null
        unsaved = null
        places += 1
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
        if (saves) store(offset)
        // Only now: a finger can have ended it before.
        origin.value = null
    }

    /** The start of a chapter is saved only once they read on. */
    fun goTo(chapter: ReadingChapter) = move { go(text.startOf(chapter), saves = false) }

    /** The user chose it, so its place is saved. One that is no longer in the text, or whose chapter cannot be read,
     * leads to its chapter. */
    fun goTo(note: EntryNote) = move {
        val offset = note.range?.start?.toInt()
        val here = text.offset(note.entry, offset ?: 0)
        val isRead = text.chapters.any { it.entry == note.entry && it.text != null }
        if (here != null) go(here, saves = offset != null && isRead)
        // In a chapter outside the flow of the book, or back from there.
        else library.attempt {
            val (entry, folder) = library.ask { core -> core.entry(note.entry).let { it to core.folder(it.folder) } }
            save()
            if (offset != null) library.change { it.saveReadingPlace(entry.id, offset.toUInt(), entry.text) }
            open(Opening.of(entry, folder, Opening.Place.Link(entry.id, offset ?: 0)))
        }
    }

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
