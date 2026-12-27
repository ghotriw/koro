package koro

import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.ListItem
import androidx.compose.material3.ListItemDefaults
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.ModalBottomSheet
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.saveable.listSaver
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.TextRange
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.input.TextFieldValue
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import kotlinx.coroutines.launch
import uniffi.koro.EntryNote
import uniffi.koro.KoroLibraryInterface
import uniffi.koro.LibraryException
import uniffi.koro.TextChange

/** The notes of one chapter, in the order of its text. */
class ChapterNotes(val entry: String, val title: String, val notes: List<EntryNote>)

/** The notes of a whole book under its chapters, in reading order, or those of one entry. A note is kept with its chapter,
 * but to the user it is one of the book. */
fun loadNotes(library: KoroLibraryInterface, id: String, isBook: Boolean): List<ChapterNotes> {
    if (!isBook) return listOf(ChapterNotes(id, library.entry(id).title, library.notes(id))).filter { it.notes.isNotEmpty() }
    val notes = library.folderNotes(id).groupBy { it.entry }
    return library.entries(id).mapNotNull { entry -> notes[entry.id]?.let { ChapterNotes(entry.id, entry.title, it) } }
}

/** The quote, followed by the comment if there is one. */
val EntryNote.copied: String get() = if (comment.isEmpty()) quote else "$quote\n\n$comment"

fun copied(chapters: List<ChapterNotes>, isBook: Boolean): String = chapters.joinToString("\n\n\n") { chapter ->
    (listOfNotNull(chapter.title.takeIf { isBook }) + chapter.notes.map { it.copied }).joinToString("\n\n")
}

/** `current` is the chapter that is read now: the list opens at its notes. */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun NotesSheet(id: String, isBook: Boolean, current: String?, close: () -> Unit, choose: (EntryNote) -> Unit) {
    val library = LocalLibrary.current
    var chapters by remember { mutableStateOf<List<ChapterNotes>?>(null) }
    LaunchedEffect(id, library.noteRevision, library.entryRevision) {
        library.attempt { chapters = library.ask { loadNotes(it, id, isBook) } }
    }
    // Writing outlives a turn of the phone.
    var edited by rememberSaveable { mutableStateOf<String?>(null) }
    val copy = rememberCopy()

    ModalBottomSheet(close) {
        val shown = chapters ?: return@ModalBottomSheet
        Row(Modifier.fillMaxWidth().padding(start = 16.dp, end = 8.dp), Arrangement.SpaceBetween, Alignment.CenterVertically) {
            Text("Notes", Modifier.semantics { heading() }, style = MaterialTheme.typography.titleLarge)
            if (shown.isNotEmpty()) TextButton({ copy(copied(shown, isBook)) }) { Text("Copy all") }
        }
        if (shown.isEmpty()) {
            Text(
                "There are no notes yet. Select text in the reader and choose “Save as a note”.",
                Modifier.padding(16.dp).padding(bottom = 32.dp),
                MaterialTheme.colorScheme.onSurfaceVariant,
            )
            return@ModalBottomSheet
        }
        val first = remember {
            val before = shown.takeWhile { it.entry != current }
            if (before.size == shown.size) 0 else before.sumOf { it.notes.size + if (isBook) 1 else 0 }
        }
        LazyColumn(state = rememberLazyListState(first)) {
            for (chapter in shown) {
                if (isBook) item(chapter.entry) {
                    Text(
                        chapter.title,
                        Modifier.padding(horizontal = 16.dp).padding(top = 16.dp, bottom = 4.dp).semantics { heading() },
                        MaterialTheme.colorScheme.primary,
                        style = MaterialTheme.typography.titleSmall,
                    )
                }
                items(chapter.notes, key = { it.id }) { note ->
                    NoteRow(
                        note,
                        open = { choose(note) },
                        copy = { copy(note.copied) },
                        edit = { edited = note.id },
                        delete = { library.change { it.deleteNote(note.id) } },
                    )
                }
            }
        }
    }
    val shown = chapters ?: return
    edited?.let { id ->
        val note = shown.firstNotNullOfOrNull { chapter -> chapter.notes.find { it.id == id } }
        CommentEditor(id, note, copy) {
            Draft.drop(id)
            edited = null
        }
    }
}

@Composable
private fun NoteRow(note: EntryNote, open: () -> Unit, copy: () -> Unit, edit: () -> Unit, delete: () -> Unit) {
    var showsMenu by remember { mutableStateOf(false) }
    fun choose(action: () -> Unit) {
        showsMenu = false
        action()
    }
    ListItem(
        headlineContent = { Text(note.quote, fontFamily = FontFamily.Serif, maxLines = 8, overflow = TextOverflow.Ellipsis) },
        supportingContent = if (note.comment.isEmpty() && note.range != null) null else ({
            Column {
                if (note.comment.isNotEmpty()) Text(note.comment)
                if (note.range == null) Text("No longer in the text", color = MaterialTheme.colorScheme.error)
            }
        }),
        trailingContent = {
            Box {
                IconButton({ showsMenu = true }) { Icon(painterResource(R.drawable.more), "More") }
                DropdownMenu(showsMenu, { showsMenu = false }) {
                    DropdownMenuItem({ Text(if (note.comment.isEmpty()) "Add a comment" else "Edit the comment") }, { choose(edit) })
                    DropdownMenuItem({ Text("Copy") }, { choose(copy) })
                    DropdownMenuItem({ Text("Delete") }, { choose(delete) })
                }
            }
        },
        colors = ListItemDefaults.colors(containerColor = Color.Transparent),
        modifier = Modifier.clickable(onClick = open),
    )
}

/** A comment that is being written. `started` is what the user started from. */
class Draft(val note: String, val started: String, written: String = started) {
    // The user goes on after what is there.
    var text by mutableStateOf(TextFieldValue(written, TextRange(written.length)))

    companion object {
        /** Those that were on the screen when it was taken down, such as for a turn of the phone. */
        private val kept = HashMap<String, Draft>()
        /** Android ends an app that wants to keep about a megabyte for all its screens. */
        const val LONGEST = 20_000

        /** A long one outlives the screen, but not the process. */
        val Saver = listSaver<Draft, String>(
            save = {
                kept[it.note] = it
                val written = it.text.text
                if (it.started.length + written.length > LONGEST) listOf(it.note) else listOf(it.note, it.started, written)
            },
            restore = { saved -> kept.remove(saved[0]) ?: if (saved.size == 3) Draft(saved[0], saved[1], saved[2]) else null },
        )

        /** It is saved, or given up. */
        fun drop(note: String) { kept.remove(note) }
    }
}

/** Stays open with what the user wrote until it is saved or they give it up. `note` is as it is now; none when it was deleted
 * meanwhile. */
@Composable
private fun CommentEditor(id: String, note: EntryNote?, copy: (String) -> Unit, close: () -> Unit) {
    val library = LocalLibrary.current
    val scope = rememberCoroutineScope()
    val draft = rememberSaveable(id, saver = Draft.Saver) { Draft(id, note?.comment.orEmpty()) }
    var isSaving by remember { mutableStateOf(false) }
    var asksToDiscard by remember { mutableStateOf(false) }
    var asksToReplace by remember { mutableStateOf(false) }

    fun save(from: String) {
        isSaving = true
        scope.launch {
            try {
                val isDone = library.attempt {
                    try {
                        library.askInOrder { it.setComment(id, TextChange(from, draft.text.text.trim())) }
                    } catch (_: LibraryException.ChangedMeanwhile) {
                        asksToReplace = true
                    }
                }
                if (isDone && !asksToReplace) close()
            } finally {
                isSaving = false
            }
        }
    }
    val hasChanges = draft.text.text != draft.started
    fun leave() {
        if (isSaving) return
        if (hasChanges) asksToDiscard = true else close()
    }
    val isGone = note == null
    LaunchedEffect(isGone) { if (isGone && !hasChanges) close() }

    AlertDialog(
        onDismissRequest = ::leave,
        title = { Text(if (isGone) "This note was deleted" else "Comment") },
        text = {
            Column(verticalArrangement = Arrangement.spacedBy(12.dp)) {
                if (note == null) Text("Your comment cannot be saved any more, but you can copy it.")
                else Text(note.quote, maxLines = 4, overflow = TextOverflow.Ellipsis, fontFamily = FontFamily.Serif)
                OutlinedTextField(draft.text, { draft.text = it }, Modifier.fillMaxWidth(), enabled = !isSaving, minLines = 3)
            }
        },
        confirmButton = {
            if (isGone) TextButton({ copy(draft.text.text) }) { Text("Copy") }
            else TextButton({ save(draft.started) }, enabled = !isSaving) { Text("Save") }
        },
        dismissButton = { TextButton(::leave, enabled = !isSaving) { Text("Cancel") } },
    )
    if (asksToDiscard) AlertDialog(
        onDismissRequest = { asksToDiscard = false },
        text = { Text("Discard your changes?") },
        confirmButton = { TextButton(close) { Text("Discard") } },
        dismissButton = { TextButton({ asksToDiscard = false }) { Text("Keep editing") } },
    )
    if (asksToReplace && note != null) AlertDialog(
        onDismissRequest = { asksToReplace = false },
        text = { Text("The comment was changed elsewhere meanwhile. It is now:\n\n${note.comment.ifEmpty { "(empty)" }}") },
        confirmButton = {
            TextButton({
                asksToReplace = false
                // What it is now, as the user was shown.
                save(note.comment)
            }) { Text("Replace it with mine") }
        },
        dismissButton = { TextButton({ asksToReplace = false }) { Text("Keep editing") } },
    )
}
