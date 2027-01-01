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
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import uniffi.koro.EntryNote
import uniffi.koro.KoroLibraryInterface
import uniffi.koro.LibraryException
import uniffi.koro.NoteSection
import uniffi.koro.NotesScope
import uniffi.koro.TextChange

/** The notes of a whole book under its chapters, or those of one entry. */
fun loadNotes(library: KoroLibraryInterface, id: String, isBook: Boolean): List<NoteSection> =
    library.notes(if (isBook) NotesScope.Book(id) else NotesScope.Entry(id))

private val NoteSection.title: String get() = entry?.title ?: "Without Entry"

/** The quote, followed by the comment if there is one. */
val EntryNote.copied: String get() = if (comment.isEmpty()) quote else "$quote\n\n$comment"

val NoteSection.heading get() = book?.let { "$it — $title" } ?: title

fun NoteSection.opening(note: EntryNote): Opening? = entry?.let {
    val place = note.range?.let { range -> Opening.Place.Chosen(note, range.start.toInt()) }
        ?: if (book != null) Opening.Place.Chapter(it.id, null) else Opening.Place.Saved
    Opening.of(it, place)
}

fun copied(chapters: List<NoteSection>, isBook: Boolean, all: Boolean = false): String = chapters.joinToString("\n\n\n") { chapter ->
    (listOfNotNull(if (all) chapter.heading else chapter.title.takeIf { isBook }) + chapter.notes.map { it.copied }).joinToString("\n\n")
}

/** `current` is the chapter that is read now: the list opens at its notes. */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun NotesSheet(id: String?, isBook: Boolean, current: String?, close: () -> Unit, openAll: ((Opening) -> Unit)? = null, choose: (EntryNote) -> Unit) {
    val library = LocalLibrary.current
    var chapters by remember { mutableStateOf<List<NoteSection>?>(null) }
    LaunchedEffect(id, library.noteRevision, library.entryRevision, if (id == null) library.folders else null) {
        library.attempt { chapters = library.ask { if (id == null) it.notes(NotesScope.All) else loadNotes(it, id, isBook) } }
    }
    // Writing outlives a turn of the phone.
    var edited by rememberSaveable { mutableStateOf<String?>(null) }
    val copy = rememberCopy()

    ModalBottomSheet(close) {
        val shown = chapters ?: return@ModalBottomSheet
        Row(Modifier.fillMaxWidth().padding(start = 16.dp, end = 8.dp), Arrangement.SpaceBetween, Alignment.CenterVertically) {
            Text("Notes", Modifier.semantics { heading() }, style = MaterialTheme.typography.titleLarge)
            if (shown.isNotEmpty()) TextButton({ copy(copied(shown, isBook, id == null)) }) { Text("Copy all") }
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
            val before = shown.takeWhile { it.id != current }
            if (before.size == shown.size) 0 else before.sumOf { it.notes.size + if (isBook) 1 else 0 }
        }
        LazyColumn(state = rememberLazyListState(first)) {
            for (chapter in shown) {
                if (isBook) item(chapter.id) {
                    Text(
                        if (id == null) chapter.heading else chapter.title,
                        Modifier.padding(horizontal = 16.dp).padding(top = 16.dp, bottom = 4.dp).semantics { heading() },
                        MaterialTheme.colorScheme.primary,
                        style = MaterialTheme.typography.titleSmall,
                    )
                }
                items(chapter.notes, key = { it.id }) { note ->
                    NoteRow(
                        note,
                        open = {
                            if (openAll == null) choose(note)
                            else chapter.opening(note)?.let(openAll)
                        },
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
        CommentEditor(id, note) {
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

/** Stays open with what the user wrote until it is saved or they give it up. `note` is as it is now; none when it was deleted
 * meanwhile. */
@Composable
private fun CommentEditor(id: String, note: EntryNote?, dismiss: () -> Unit) {
    val operation = editorSave(dismiss)
    if (operation.done) return
    val copy = rememberCopyThen()
    val writing = writing("note-$id") { Draft(note?.comment.orEmpty()) }
    val draft = writing.value
    if (draft == null) {
        if (writing.failed) Question("The comment could not be opened.", dismiss) {}
        return
    }
    fun close() {
        writing.drop()
        dismiss()
    }
    val isSaving = operation.busy
    var asksToDiscard by remember { mutableStateOf(false) }
    val asksToReplace = operation.conflict is LibraryException.ChangedMeanwhile

    fun save(from: String) = operation.comment(writing, id, TextChange(from, draft.text.trim()))
    val hasChanges = draft.text != draft.started
    fun leave() {
        if (isSaving) return
        if (hasChanges) asksToDiscard = true else close()
    }
    val isGone = note == null || operation.conflict is LibraryException.NoteDeleted
    LaunchedEffect(isGone) { if (isGone && !hasChanges && !isSaving) close() }

    AlertDialog(
        onDismissRequest = ::leave,
        title = { Text(if (isGone) "This note was deleted" else "Comment") },
        text = {
            Column(verticalArrangement = Arrangement.spacedBy(12.dp)) {
                if (isGone || note == null) Text("Your comment cannot be saved any more, but you can copy it.")
                else Text(note.quote, maxLines = 4, overflow = TextOverflow.Ellipsis, fontFamily = FontFamily.Serif)
                OutlinedTextField(draft.text, { writing.update(draft.copy(text = it)) }, Modifier.fillMaxWidth(), enabled = !isSaving, minLines = 3)
            }
        },
        confirmButton = {
            if (isGone) TextButton({ copy(draft.text, ::close) }, enabled = !isSaving) { Text("Copy the comment and close") }
            else TextButton({ save(draft.started) }, enabled = !isSaving) { Text("Save") }
        },
        dismissButton = { TextButton(::leave, enabled = !isSaving) { Text("Cancel") } },
    )
    if (asksToDiscard) AlertDialog(
        onDismissRequest = { asksToDiscard = false },
        title = { Text("Discard your changes?") },
        confirmButton = { DeletingChoice("Discard changes", ::close) },
        dismissButton = { TextButton({ asksToDiscard = false }) { Text("Keep editing") } },
    )
    if (asksToReplace && note != null) AlertDialog(
        onDismissRequest = { operation.conflict = null },
        title = { Text("The comment was changed elsewhere") },
        text = { Text("It is now:\n\n${note.comment.ifEmpty { "(empty)" }}") },
        confirmButton = {
            DeletingChoice("Replace it with mine") {
                operation.conflict = null
                // What it is now, as the user was shown.
                save(note.comment)
            }
        },
        dismissButton = { TextButton({ operation.conflict = null }) { Text("Keep editing") } },
    )
}
