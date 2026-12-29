package koro

import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import java.util.UUID
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.launch
import uniffi.koro.LibraryException
import uniffi.koro.TextChange

/** One opening of an editor. The activity can go away between a commit and its answer. */
class EditorSave(private val library: LibraryModel, private val scope: CoroutineScope) {
    var busy by mutableStateOf(false)
        private set
    var done by mutableStateOf(false)
        private set
    var conflict by mutableStateOf<LibraryException?>(null)
    var other by mutableStateOf<Draft?>(null)
        private set

    fun run(entry: String? = null, handleConflict: Boolean = false, change: suspend () -> Unit) {
        if (busy || done) return
        busy = true
        conflict = null
        scope.launch(start = CoroutineStart.UNDISPATCHED) {
            try {
                val ok = library.attempt {
                    try {
                        change()
                    } catch (error: LibraryException) {
                        if (!handleConflict) throw error
                        when (error) {
                            is LibraryException.ChangedMeanwhile -> {
                                if (entry != null) other = library.readDraft(entry)
                                conflict = error
                            }
                            is LibraryException.RecordingWouldBeLost, is LibraryException.EntryDeleted,
                            is LibraryException.FolderDeleted, is LibraryException.NoteDeleted -> conflict = error
                            else -> throw error
                        }
                    }
                }
                done = ok && conflict == null
            } finally {
                busy = false
            }
        }
    }

    fun comment(writing: Writing, id: String, change: TextChange) = run(handleConflict = true) {
        library.askInOrder { it.setComment(id, change) }
        writing.erase()
    }

    fun entry(
        writing: Writing, draft: Draft, folder: String, id: String?, remove: Boolean,
        checkRecording: suspend () -> Unit = {}, attach: (String) -> Unit,
    ) = run(id, handleConflict = true) {
        if (id == null) writing.persist(draft)
        if (draft.recording.isNotEmpty()) checkRecording()
        val new = library.askInOrder { draft.save(it, folder, id, remove) }
        // The entry already exists. No pending draft write may recreate it during a long copy.
        writing.erase()
        if (new != null && draft.recording.isNotEmpty()) attach(new)
    }
}

suspend fun LibraryModel.readDraft(id: String) = askInOrder {
    val entry = it.entryForEditing(id)
    Draft(entry.markdown, entry.title)
}

@Composable
fun editorSave(close: () -> Unit): EditorSave {
    val library = LocalLibrary.current
    val key = rememberSaveable { UUID.randomUUID().toString() }
    val save = library.editor(key)
    DisposableEffect(key) {
        onDispose { if (!save.busy && !save.done) library.forgetEditor(key) }
    }
    LaunchedEffect(save.done) {
        if (save.done) {
            library.forgetEditor(key)
            close()
        }
    }
    return save
}
