package koro

import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.platform.LocalContext
import java.io.DataInputStream
import java.io.DataOutputStream
import java.io.EOFException
import java.io.File
import java.io.IOException
import java.util.UUID
import kotlinx.coroutines.CompletableDeferred
import uniffi.koro.LibraryException
import java.nio.file.Files
import java.nio.file.StandardCopyOption.ATOMIC_MOVE
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import uniffi.koro.KoroLibraryInterface
import uniffi.koro.TextChange

data class Draft(
    val started: String,
    val original: String = "",
    val text: String = started,
    val title: String = original,
    val recording: String = "",
    val tempo: Double = 1.0,
    val newId: String? = null,
) {
    fun asNew() = copy(newId = UUID.randomUUID().toString())

    val changed get() = text != started || title != original || recording.isNotEmpty()

    val copied get() = if (title.isBlank()) text else "$title\n\n$text"

    fun replace(other: Draft) = other.copy(
        title = if (title == original) other.title else title,
        text = if (text == started) other.text else text,
    )

    fun save(core: KoroLibraryInterface, folder: String, id: String?, agreed: String?): String? {
        if (id == null) return core.addEntryWithId(folder, title.trim(), text, requireNotNull(newId))
        fun change(from: String, to: String) = if (from == to) null else TextChange(from, to)
        core.editEntry(id, if (title == original) null else change(original, title.trim()), change(started, text), agreed)
        return null
    }
}

private val canonicalId = Regex("[0-9a-fA-F]{8}(-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}")

class DraftFile(private val file: File, private val delete: (File) -> Unit = { Files.deleteIfExists(it.toPath()) }) {
    fun read(newEntry: Boolean = false): Draft? {
        if (!file.exists()) return null
        return DataInputStream(file.inputStream().buffered()).use { input ->
            fun field(): String {
                val length = input.readInt()
                if (length !in 0..file.length()) throw EOFException()
                return ByteArray(length).also { input.readFully(it) }.decodeToString()
            }
            val draft = Draft(field(), field(), field(), field(), field(), input.readDouble())
            val id = try {
                input.readUTF().ifEmpty { null }
            } catch (_: java.io.UTFDataFormatException) {
                throw EOFException()
            }
            // UUID.fromString also accepts abbreviated groups that UniFFI cannot lift.
            if ((newEntry && id == null) || (id != null && !canonicalId.matches(id))) throw EOFException()
            draft.copy(newId = id)
        }
    }

    fun write(value: Draft?) {
        val temp = File(file.parentFile, file.name + ".new")
        try {
            if (value == null) {
                delete(file)
                return
            }
            val stream = temp.outputStream()
            DataOutputStream(stream.buffered()).use { output ->
                for (field in listOf(value.started, value.original, value.text, value.title, value.recording)) {
                    val bytes = field.encodeToByteArray()
                    output.writeInt(bytes.size)
                    output.write(bytes)
                }
                output.writeDouble(value.tempo)
                output.writeUTF(value.newId.orEmpty())
                output.flush()
                // Else a phone that goes out leaves an empty file under the right name.
                stream.fd.sync()
            }
            Files.move(temp.toPath(), file.toPath(), ATOMIC_MOVE)
        } finally {
            Files.deleteIfExists(temp.toPath())
        }
    }
}

// A later opening waits for earlier writes, including a discard. Only the latest pending keystroke matters.
private val disk = CoroutineScope(Dispatchers.IO.limitedParallelism(1) + SupervisorJob())

class Writing(
    private val file: DraftFile,
    private val library: LibraryModel,
    private val scope: CoroutineScope = disk,
    private val main: CoroutineDispatcher = Dispatchers.Main,
) {
    var value by mutableStateOf<Draft?>(null)
        private set
    var failed by mutableStateOf(false)
        private set
    private data class Write(val draft: Draft?, val saved: CompletableDeferred<Unit>? = null)
    private val updates = Channel<Write>(Channel.CONFLATED)

    private lateinit var writer: kotlinx.coroutines.Job

    fun start(newEntry: Boolean = false, initial: suspend () -> Draft) {
        writer = scope.launch {
            val loaded = library.attempt {
                val saved = try {
                    file.read(newEntry)
                } catch (_: EOFException) {
                    // It would keep the entry from being edited for ever.
                    withContext(main) { library.problem = "What was written before is damaged and could not be brought back." }
                    null
                }
                val restored = when {
                    saved == null -> initial()
                    saved.newId != null && committed(saved.newId) -> {
                        removeSavedDraft()
                        initial()
                    }
                    else -> saved
                }
                withContext(main) { value = restored }
            }
            if (!loaded) withContext(main) { failed = true }
            for ((draft, saved) in updates) {
                try {
                    file.write(draft)
                    saved?.complete(Unit)
                } catch (error: IOException) {
                    if (saved != null) saved.completeExceptionally(error)
                    else withContext(main) { library.problem = error.message }
                }
            }
        }
    }

    fun update(draft: Draft) {
        value = draft
        updates.trySend(Write(draft))
    }

    private suspend fun committed(id: String): Boolean = try {
        library.ask { it.entry(id) }
        true
    } catch (_: LibraryException.EntryDeleted) {
        // The ID may never have been used. Only the add can distinguish a tombstone.
        false
    }

    /** The editor disables changes before this call. The worker drains the write even if the screen goes away. */
    suspend fun persist(draft: Draft) {
        val saved = CompletableDeferred<Unit>()
        value = draft
        updates.send(Write(draft, saved))
        saved.await()
    }

    private suspend fun removeSavedDraft() {
        try {
            file.write(null)
        } catch (error: IOException) {
            withContext(main) { library.problem = "Saved, but the draft could not be removed. ${error.message}" }
        }
    }

    suspend fun erase() {
        updates.close()
        writer.join()
        withContext(scope.coroutineContext.minusKey(kotlinx.coroutines.Job)) { removeSavedDraft() }
    }

    fun drop() { updates.trySend(Write(null)) }
    fun stop() { updates.close() }
}

@Composable
fun writing(key: String, newEntry: Boolean = false, initial: suspend () -> Draft): Writing {
    val library = LocalLibrary.current
    val directory = LocalContext.current.noBackupFilesDir
    val writing = remember(key) { Writing(DraftFile(File(directory, "draft-$key")), library) }
    DisposableEffect(writing) {
        writing.start(newEntry, initial)
        onDispose { writing.stop() }
    }
    return writing
}
