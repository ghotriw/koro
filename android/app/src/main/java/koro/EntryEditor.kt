package koro

import android.net.Uri
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts.OpenDocument
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.imePadding
import androidx.compose.foundation.layout.padding
import androidx.compose.material3.Button
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.unit.dp
import androidx.compose.ui.window.Dialog
import kotlinx.coroutines.launch
import uniffi.koro.Entry
import uniffi.koro.LibraryException

fun reordered(entries: List<Entry>, index: Int, step: Int): List<String> =
    entries.map { it.id }.toMutableList().apply { add(index + step, removeAt(index)) }

@Composable
fun EntryActions(entry: Entry, entries: List<Entry>, edit: () -> Unit) {
    val library = LocalLibrary.current
    val scope = rememberCoroutineScope()
    val copy = rememberCopy()
    var move by remember { mutableStateOf(false) }
    var delete by remember { mutableStateOf(false) }
    val index = entries.indexOf(entry)
    fun order(step: Int) = library.change { it.orderEntries(entry.folder, reordered(entries, index, step)) }
    Actions("Actions for ${entry.title}") { choose ->
        FinishedAction(entry, choose)
        Action("Copy text") { choose { scope.launch { library.attempt { copy(library.ask { it.entryForEditing(entry.id) }.let { "${it.title}\n\n${it.markdown}" }) } } } }
        Action("Edit") { choose(edit) }
        Action("Move to…") { choose { move = true } }
        if (index > 0) Action("Move up") { choose { order(-1) } }
        if (index < entries.lastIndex) Action("Move down") { choose { order(1) } }
        Action("Delete") { choose { delete = true } }
    }
    if (move) Move(entry.title, entry.folder, null, { move = false }) { folder ->
        library.change { it.moveEntry(entry.id, requireNotNull(folder)) }
    }
    if (delete) Question("Delete “${entry.title}”?", { delete = false }, "Its notes go with it. This cannot be undone.") {
        DeletingChoice("Delete") { delete = false; library.change { it.deleteEntry(entry.id) } }
    }
}

@Composable
fun FinishedAction(entry: Entry, choose: (() -> Unit) -> Unit) {
    val library = LocalLibrary.current
    val finish = entry.finishedAt == null
    Action(if (finish) "Mark as Finished" else "Mark as Unfinished") {
        choose { library.change { it.setFinished(entry.id, finish) } }
    }
}

private enum class Ask { Discard, Replace, Deleted, Recording }

@Composable
fun EntryEditor(folder: String, id: String?, dismiss: () -> Unit) {
    val library = LocalLibrary.current
    val context = LocalContext.current.applicationContext
    val copy = rememberCopyThen()
    val operation = editorSave(dismiss)
    if (operation.done) return
    val writing = writing(if (id == null) "new-$folder" else "entry-$id", newEntry = id == null) {
        if (id == null) Draft("").asNew() else library.readDraft(id)
    }
    val draft = writing.value
    val busy = operation.busy
    var discard by remember { mutableStateOf(false) }
    val conflict = operation.conflict
    val ask = when (conflict) {
        is LibraryException.ChangedMeanwhile -> Ask.Replace
        is LibraryException.RecordingWouldBeLost -> Ask.Recording
        is LibraryException.EntryDeleted, is LibraryException.FolderDeleted -> Ask.Deleted
        else -> if (discard) Ask.Discard else null
    }
    fun finish() {
        writing.drop()
        dismiss()
    }
    fun leave() {
        if (busy) return
        if (draft?.changed == true) discard = true else finish()
    }
    if (draft == null) {
        Question(if (writing.failed) "The entry could not be opened." else "Opening entry…", { if (!busy) dismiss() }) {}
        return
    }
    fun save(value: Draft = draft, target: String? = id, agreed: String? = null) {
        val uri = Uri.parse(value.recording)
        operation.entry(writing, value, folder, target, agreed, { checkRecording(context, uri) }) { new ->
            attachRecording(library, context, new, uri, value.tempo, emptyList(), fromDraft = true)
        }
    }
    var selected by rememberSaveable { mutableStateOf<Uri?>(null) }
    val pick = rememberLauncherForActivityResult(OpenDocument()) { selected = it }
    Dialog(::leave) {
        Surface(shape = MaterialTheme.shapes.large) {
            Column(Modifier.padding(16.dp).imePadding()) {
                // Keep the actions in place while the keyboard changes the space for the fields.
                Row {
                    TextButton(::leave, enabled = !busy) { Text("Cancel") }
                    Button({ save() }, colors = koroButtonColors(), enabled = !busy && draft.title.isNotBlank() && draft.text.isNotBlank()) { Text("Save") }
                }
                BoxWithConstraints(Modifier.weight(1f)) {
                    val bodyHeight = (maxHeight - 128.dp).coerceAtLeast(120.dp)
                    Column(Modifier.verticalScroll(rememberScrollState())) {
                        OutlinedTextField(draft.title, { writing.update(draft.copy(title = it)) }, enabled = !busy, singleLine = true, label = { Text("Title") })
                        OutlinedTextField(draft.text, { writing.update(draft.copy(text = it)) }, Modifier.height(bodyHeight).fillMaxWidth(),
                            enabled = !busy, label = { Text("Markdown") })
                        if (id == null) {
                            if (draft.recording.isEmpty()) TextButton({ pick.launch(arrayOf("audio/*", "application/ogg")) }, enabled = !busy) { Text("Add recording…") }
                            else TextButton({
                                writing.update(draft.copy(recording = ""))
                            }, enabled = !busy) { Text("Remove recording (${draft.tempo}×)") }
                        }
                    }
                }
            }
        }
    }
    selected?.let { uri ->
        RecordingDialog(Picking("", draft.title, null, false), uri, { selected = null }) {
            keepRecording(context, uri, library)
            writing.update(draft.copy(recording = uri.toString(), tempo = it))
            selected = null
        }
    }
    fun cancel() { discard = false; operation.conflict = null }
    when (ask) {
        Ask.Discard -> Question("Discard your changes?", ::cancel, cancelTitle = "Keep editing") {
            DeletingChoice("Discard changes", ::finish)
        }
        Ask.Recording -> Question("Delete the recording?", ::cancel, "Nothing in the new text matches the recording of this entry.") {
            val hash = (conflict as LibraryException.RecordingWouldBeLost).recording
            DeletingChoice("Save and delete the recording") { save(agreed = hash) }
        }
        Ask.Replace -> Question(
            "This entry was changed elsewhere", ::cancel,
            "Another window or device saved it while you were writing. If you take the other one, your title and text are copied.", "Keep editing",
        ) {
            val latest = requireNotNull(operation.other)
            DeletingChoice("Replace it with mine") {
                val merged = draft.replace(latest)
                writing.update(merged)
                save(merged)
            }
            TextButton({ copy(draft.copied) { writing.update(latest); cancel() } }) { Text("Take the other one") }
        }
        Ask.Deleted -> Question(
            if (operation.conflict is LibraryException.FolderDeleted) "This folder was deleted" else "This entry was deleted", ::cancel,
            "It was deleted in another window or on another device while you were writing.", "Keep editing",
        ) {
            if (operation.conflict is LibraryException.EntryDeleted && library.folders.orEmpty().any { it.id == folder }) {
                TextButton({ save(draft.asNew(), target = null) }) { Text("Save as a new entry") }
            }
            TextButton({ copy(draft.copied, ::finish) }) { Text("Copy the text and close") }
        }
        null -> Unit
    }
}
