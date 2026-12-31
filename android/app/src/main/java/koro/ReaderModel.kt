package koro

import androidx.compose.runtime.MutableState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.compose.ui.text.TextRange
import java.io.IOException
import java.io.Serializable
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.cancelAndJoin
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import uniffi.koro.EntryNote
import uniffi.koro.KoroLibraryInterface
import uniffi.koro.LibraryException
import uniffi.koro.NewNote
import uniffi.koro.OpeningPlace
import uniffi.koro.ReaderEvent
import uniffi.koro.ReadingChapter
import uniffi.koro.ReadingPlace
import uniffi.koro.ReadingSpan
import uniffi.koro.SpokenWord
import uniffi.koro.TextPlace
import uniffi.koro.TextTarget

/** A text that was read to be shown, and the offset it opens at. `isChosen`: that is not where the user was in it, which is
 * `saved`. `book` is the one it is a part of, also when it is a chapter that is read on its own. */
class OpenedText(
    val title: String,
    val book: String?,
    val text: ReaderText,
    val images: Map<String, String>,
    val offset: Int,
    val isChosen: Boolean,
    val saved: Int = offset,
)

/** The text of a book, or of one entry. `left` is where it was when this reader was on the screen before. */
fun openText(library: KoroLibraryInterface, opening: Opening, left: Int?): OpenedText {
    val started = System.nanoTime()
    // Where this reader was goes before where it was opened first, and a place that is known already is not looked up.
    val chapter = (opening.place as? Opening.Place.Chapter)?.takeIf { left == null }
    val asked = if (chapter == null) OpeningPlace.Saved else OpeningPlace.Chapter(chapter.entry, chapter.anchor)
    val open = if (opening.isBook) library.openBook(opening.id, asked) else library.openEntry(opening.id, asked)
    val text = ReaderText(open.text)
    fun offset(place: ReadingPlace?) = place?.let { text.offset(it.entry, it.offset.toInt()) } ?: 0
    val saved = offset(open.place)
    val offset = left ?: when (val place = opening.place) {
        is Opening.Place.Link -> offset(ReadingPlace(place.entry, place.offset.toUInt()))
        is Opening.Place.Chosen -> text.offset(place.entry, if (text.has(place)) place.offset else 0) ?: 0
        is Opening.Place.Chapter, Opening.Place.Saved -> saved
    }
    val isChosen = if (left != null) left != saved else opening.place != Opening.Place.Saved
    log("opened ${text.text.length} characters, ${text.blocks.size} blocks", started)
    return OpenedText(open.title, open.book, text, open.images, offset.coerceIn(0, text.text.length), isChosen, saved)
}

/** Whether the place of the note is one in this text: it can have been edited since. */
private fun ReaderText.has(place: Opening.Place.Chosen) = place.isIn(chapters.find { it.entry == place.entry }?.text)

/** What came of opening a text. */
sealed interface Opened {
    class Shown(val text: OpenedText) : Opened
    /** The core says that it was deleted. Only then is there nothing to stay for. */
    data object Gone : Opened
    /** It is still there, and can be tried again. */
    class Failed(val reason: String) : Opened
}

/** After all that was done before: the last thing can be the place of this text. */
suspend fun LibraryModel.open(opening: Opening, left: Int?): Opened = try {
    Opened.Shown(askInOrderWithPlayer { openText(it, opening, left) })
} catch (_: LibraryException.EntryDeleted) {
    Opened.Gone
} catch (_: LibraryException.FolderDeleted) {
    Opened.Gone
} catch (error: LibraryException) {
    Opened.Failed(error.toString())
} catch (error: IOException) {
    Opened.Failed(error.message ?: error.toString())
}

/** The line a third down the screen, where the user reads: what they have just heard or read stays in sight above it. */
interface ReadingLine {
    /** The offset it starts at. */
    fun current(): Int
    /** Brings the line of an offset there. A finger that takes the text cancels it. */
    suspend fun show(offset: Int)
    /** As `show`, softly when it is near. A line that is there already stays. */
    suspend fun reveal(offset: Int)
}

/** What the core had of a reader. The offset of its line does not say it: a word that is spoken is somewhere in the line. */
data class Known(val follows: Boolean, val isAway: Boolean) : Serializable

/**
 * An open text: where the user is in it, and what they do there. It saves nothing itself: it tells the player, and the core
 * decides what a place means.
 *
 * `left` is where this reader opens again. `origin` restores the player's place before the first link, while
 * `returnTarget` leads back to the first link since dismissal. Both survive the process, as does the last
 * status from the core (`was`). `open` shows another text, and `browse` an address.
 */
class ReaderModel(
    private val library: LibraryModel,
    private val scope: CoroutineScope,
    private val text: ReaderText,
    private val line: ReadingLine,
    val playback: ReaderPlayback,
    private val book: String?,
    private val left: MutableState<Int?>,
    private val origin: MutableState<Int?>,
    private val returnTarget: MutableState<Int?>,
    private val was: MutableState<Known?>,
    private val open: (Opening) -> Unit,
    private val browse: (String) -> Unit,
) {
    /** The text of a note reference the user tapped. */
    var note by mutableStateOf<TextTarget.Note?>(null)

    /** The place at the line, or the one that was shown last: the start and the end of a text do not come to the line. */
    private var offset = 0
    /** That place as the text shows it: while the text is held the sound goes on without it. */
    private var displayed by mutableIntStateOf(0)
    /** The line that was there when a place was told, or shown; none while a place is being shown. */
    private var known by mutableStateOf<Int?>(null)
    /** Where the user is, also while they scroll. */
    val place: Int get() {
        val now = line.current()
        return if (known == null || now == known) displayed else now
    }
    private var moving: Job? = null
    /** The text got another size during a move, which goes on: its place is shown once more. */
    private var isResized = false

    /** Where the text goes with the sound; none when it does not. */
    var follow: TextRange? = null
        private set
    /** Where it went along last. */
    private var reached: TextRange? = null
    private var along: Job? = null
    /** The user moved or touched the text, so for a moment it does not go along. */
    private var hold: Job? = null
    /** There is a finger on the text. */
    private var isHeld = false
    /** The player had the text go along when it was heard of last. */
    private var wentAlong = false
    /** The core is told of the link again. Until then what it says is about a reader that followed none. */
    private var isReturning = false

    /** Shows the text where it is opened, and tells the player. */
    fun begin(shown: OpenedText, place: Opening.Place) {
        offset = shown.offset
        playback.tellPlace = ::tellPlace
        playback.changed = ::soundMoved
        if (playback.isRegistered) {
            // It was under another screen, and the sound went on.
            playback.send(ReaderEvent.Shown)
            soundMoved()
        } else {
            val (origin, was) = origin.value to was.value
            if (origin != null && was?.isAway == true) {
                openAway(if (was.follows) shown.saved else origin, shown.saved)
            } else if (left.value != null && was?.follows == true) {
                // Where the sound is, or was heard last.
                offset = shown.saved
                place(offset)?.let { tellOpened(it, isChosen = false) }
            } else {
                place(offset)?.let { tellOpened(it, shown.isChosen) }
            }
            if (place is Opening.Place.Chosen && left.value == null && text.has(place)) tell { ReaderEvent.PlaceChosen(it) }
        }
        val start = offset
        displayed = start
        move { show(start) }
    }

    /** The activity or the process is a new one, and the user was where a link led. The core gets the place it had: to it the
     * other one is no reading. One that followed had that of the sound. */
    private fun openAway(before: Int, saved: Int) {
        val place = place(before) ?: return
        isReturning = true
        tellOpened(place, isChosen = before != saved)
        playback.send(ReaderEvent.LinkFollowed)
        scope.launch {
            library.player.settle()
            isReturning = false
            soundMoved()
        }
    }

    /** The screen of this text goes. The player knows the reader until it is closed. */
    fun end() {
        tellPlace()
        playback.tellPlace = {}
        playback.changed = {}
    }

    // The place.

    /** Tells the place if the user has read on. */
    fun tellPlace() {
        val before = known ?: return
        val now = line.current()
        if (now == before) return
        known = now
        left.value = now
        offset = now
        displayed = now
        tell { ReaderEvent.ReadTo(it) }
    }

    /** Shows a place. That alone is no reading. */
    private suspend fun show(offset: Int) {
        this.offset = offset
        displayed = offset
        try {
            place { line.show(offset) }
        } finally {
            // Taken elsewhere, the user sees that first.
            follow?.let { if (offset in it.min..<it.max) reached = it else touched() }
        }
    }

    private suspend fun place(work: suspend () -> Unit) {
        known = null
        var isThere = false
        try {
            work()
            isThere = true
        } finally {
            val now = line.current()
            known = now
            // The user can take the text away before it is there.
            if (!isThere) {
                offset = now
                displayed = now
            }
            left.value = displayed
        }
    }

    /** Keep the last real reading position while the old lines are replaced. */
    fun beforeStyleChange() {
        tellPlace()
        known = null
    }

    // Playback may have moved on while the new lines were being laid out.
    fun afterStyleChange() = resized(displayed)

    /** The text has another size, and the user was at this place before that. It comes back to the line. */
    fun resized(before: Int) {
        if (moving?.isActive == true) {
            isResized = true
            return
        }
        if (before != displayed) {
            // They had scrolled there, and that is not told yet.
            offset = before
            displayed = before
            tell { ReaderEvent.ReadTo(it) }
        }
        // What is at the line now is not where they are.
        known = null
        move { show(before) }
    }

    /** The place in its chapter; none in one that cannot be read. */
    private fun place(offset: Int): TextPlace? {
        val (chapter, inside) = text.place(offset) ?: return null
        return TextPlace(chapter.entry, inside.toUInt(), chapter.text ?: return null)
    }

    private fun tell(event: (TextPlace) -> ReaderEvent) {
        val place = place(offset) ?: return
        register(place)
        playback.send(event(place))
    }

    private fun tellOpened(place: TextPlace, isChosen: Boolean) {
        playback.isRegistered = true
        playback.send(ReaderEvent.Opened(book, place, isChosen))
    }

    /** When the text opened on a chapter that cannot be read. The user is not where they were, so the place is a chosen one. */
    private fun register(place: TextPlace) { if (!playback.isRegistered) tellOpened(place, isChosen = true) }

    // What the user does.

    /** One move at a time: the last one they chose. */
    private fun move(work: suspend () -> Unit) {
        val before = moving
        along?.cancel()
        moving = scope.launch {
            before?.cancelAndJoin()
            work()
            while (isResized) {
                isResized = false
                show(displayed)
            }
        }
    }

    private suspend fun choose(offset: Int, event: (TextPlace) -> ReaderEvent) {
        tellPlace()
        show(offset)
        // Only now: a finger can have ended it before.
        tell(event)
        val before = origin.value ?: return
        library.player.settle()
        // While the sound plays the player still has the place before the link, and the way back stays.
        if (playback.status?.isAway != true && origin.value == before) origin.value = null
    }

    /** The start of a chapter is no reading until they read on. */
    fun goTo(chapter: ReadingChapter) = move { choose(text.startOf(chapter)) { ReaderEvent.ChapterOpened(it) } }

    /** The user chose it, so its place is saved. One that is no longer in the text, or whose chapter cannot be read,
     * leads to its chapter. */
    fun goTo(note: EntryNote) = move {
        val chosen = note.range?.let { Opening.Place.Chosen(note, it.start.toInt()) }
        val offset = chosen?.takeIf(text::has)?.offset
        val here = text.offset(note.entry, offset ?: 0)
        if (here != null) choose(here) { if (offset == null) ReaderEvent.ChapterOpened(it) else ReaderEvent.PlaceChosen(it) }
        // In a chapter outside the flow of the book, or back from there.
        else library.attempt {
            val entry = library.ask { it.entry(note.entry) }
            tellPlace()
            val place = chosen ?: Opening.Place.Chapter(entry.id, null)
            open(Opening.of(entry, place))
        }
    }

    val showsReturn: Boolean get() = origin.value != null && returnTarget.value != null

    fun dismissReturn() {
        // begin still needs the place the player had before the link.
        returnTarget.value = null
    }

    /** Back to where they were before they followed a link. */
    fun goBack() {
        val first = origin.value ?: return
        val before = returnTarget.value ?: return
        move {
            if (before != first) {
                choose(before) { ReaderEvent.ReturnedToLink(it) }
            } else {
                tellPlace()
                show(before)
                origin.value = null
                tell { ReaderEvent.WentBack(it) }
            }
            returnTarget.value = null
        }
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

    /** It can be an accident, so it is no reading until the user reads on, and there is a way back. */
    private suspend fun follow(entry: String, offset: Int) {
        val here = text.offset(entry, offset)
        if (here == null) {
            // From the flow of the book to a chapter outside it, or back.
            val onward = Opening.of(library.ask { it.entry(entry) }, Opening.Place.Link(entry, offset))
            tellPlace()
            open(onward)
            return
        }
        // Reading on ends the chain. Dismissing the button only resets the destination it offers.
        tellPlace()
        library.player.settle()
        val first = origin.value?.takeIf { playback.status?.isAway == true }
        val before = first?.let { returnTarget.value } ?: this.offset
        try {
            show(here)
        } finally {
            playback.send(ReaderEvent.LinkFollowed)
            origin.value = first ?: before
            returnTarget.value = before
        }
    }

    /** Plays from the word there. */
    fun tap(offset: Int) {
        // What was just scrolled to would come after the word, and be taken for the place.
        tellPlace()
        val word = place(offset) ?: return
        register(word)
        playback.send(ReaderEvent.WordTapped(word))
    }

    /** What would be noted of a selection; none when it goes over the end of a chapter, which a note belongs to. */
    fun newNote(selection: TextRange): NewNote? {
        val (chapter, start) = text.place(selection.min) ?: return null
        if (selection.max > chapter.end.toInt()) return null
        val end = selection.max - chapter.start.toInt()
        return NewNote(chapter.entry, chapter.text ?: return null, start.toUInt(), end.toUInt(), "")
    }

    fun add(note: NewNote) = library.change { it.addNote(note) }

    // The player.

    /** The chapter that the player bar controls, as it is shown. */
    val playedChapter: ReadingChapter? get() = text.chapters.find { it.entry == playback.status?.entry }

    /** It has something else to show. */
    private fun soundMoved() {
        val status = playback.status ?: return
        if (isReturning) return
        was.value = Known(status.follows, status.isAway)
        val go = playback.go
        if (go != null && go.number != playback.moved) {
            playback.moved = go.number
            val chapter = text.chapters.find { it.entry == go.place.entry && it.text == go.place.text }
            if (chapter != null) {
                val target = (chapter.start + minOf(go.place.offset, chapter.end - chapter.start)).toInt()
                if (!status.isAway) origin.value = null
                // At once: what is shown below goes from there.
                offset = target
                move { show(target) }
            }
        }
        // The player took the text along from where a link led, by a word or another chapter: there is nothing to go back to.
        // Before it says so the user can still come back: it asks first, or a tap was on no word.
        val goesAlong = status.follows && !status.isAway
        if (goesAlong && !wentAlong) origin.value = null
        wentAlong = goesAlong
        text.spoken = library.player.word?.let(::rangeOf)
        val target = playback.along?.let(::rangeOf)
        if (target == follow) return
        follow = target
        if (target == null) return
        offset = target.min
        if (hold?.isActive != true) goAlong()
    }

    /** None in a chapter that is not here, or has another text. */
    private fun rangeOf(word: SpokenWord): TextRange? = text.chapters.find { it.entry == word.entry && it.text == word.text }
        ?.let { TextRange((it.start + word.start).toInt(), (it.start + word.end).toInt()) }

    /** There is a finger on the text, or no more. */
    fun held(isHeld: Boolean) {
        this.isHeld = isHeld
        touched()
    }

    /** The text was moved in another way than by a finger, such as by a screen reader. */
    fun scrolled() { if (known != null) touched() }

    private fun touched() {
        along?.cancel()
        hold?.cancel()
        hold = scope.launch {
            // The moment begins when the text is let go.
            do delay(HOLD) while (isHeld || text.selection != null)
            hold = null
            // Also when no other word comes, in a silence. To a place without a word, as in a chapter that waits for its audio,
            // it goes only once.
            if (text.spoken != null) reached = null
            goAlong()
        }
    }

    private fun goAlong() {
        // A place the user chose comes first, and one step ends before the next.
        if (moving?.isActive == true || along?.isActive == true) return
        along = scope.launch {
            while (true) {
                val target = follow?.takeIf { it != reached } ?: break
                reached = target
                offset = target.min
                displayed = target.min
                place { line.reveal(target.min) }
            }
        }
    }

    private companion object {
        const val HOLD = 3000L
    }
}
