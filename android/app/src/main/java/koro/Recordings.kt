package koro

import android.content.Context
import android.content.Intent.FLAG_GRANT_READ_URI_PERMISSION
import android.net.Uri
import android.provider.OpenableColumns
import android.text.format.Formatter
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.Icon
import androidx.compose.material3.ListItem
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Slider
import androidx.compose.material3.Switch
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableFloatStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.produceState
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.core.content.edit
import java.io.File
import java.io.IOException
import java.io.Serializable
import java.util.Locale
import java.util.UUID
import kotlin.math.roundToInt
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import uniffi.koro.ChapterAudio
import uniffi.koro.Entry
import uniffi.koro.JobState
import uniffi.koro.LibraryException
import uniffi.koro.PlayerState
import uniffi.koro.RecordingFormat
import uniffi.koro.WaitingFor

/** How recordings are encoded, as the user has set it for all that are chosen from now on. */
class RecordingSettings(context: Context) {
    private val stored = context.getSharedPreferences("recordings", Context.MODE_PRIVATE)
    /** In kbit/s. */
    var bitRate: Int
        get() = stored.getInt("bitRate", 64)
        set(value) = stored.edit { putInt("bitRate", value) }
    var isStereo: Boolean
        get() = stored.getBoolean("isStereo", false)
        set(value) = stored.edit { putBoolean("isStereo", value) }

    fun format(tempo: Double) = RecordingFormat(tempo, bitRate.toUInt() * 1000u, isStereo)

    companion object { val bitRates = listOf(32, 48, 64, 80, 96, 128, 160, 192) }
}

@Composable
fun RecordingRows() {
    val context = LocalContext.current
    val settings = remember { RecordingSettings(context) }
    var bitRate by remember { mutableStateOf(settings.bitRate) }
    var isStereo by remember { mutableStateOf(settings.isStereo) }
    var isOpen by remember { mutableStateOf(false) }
    fun turn(stereo: Boolean) {
        isStereo = stereo
        settings.isStereo = stereo
    }
    Heading("Your recordings")
    Box {
        ListItem(
            headlineContent = { Text("Bit rate") }, supportingContent = { Text("$bitRate kbit/s") }, modifier = Modifier.clickable { isOpen = true },
        )
        DropdownMenu(isOpen, { isOpen = false }) {
            for (one in RecordingSettings.bitRates) DropdownMenuItem(
                text = { Text("$one kbit/s") },
                trailingIcon = if (one == bitRate) ({ Icon(painterResource(R.drawable.check), "Current") }) else null,
                onClick = {
                    isOpen = false
                    bitRate = one
                    settings.bitRate = one
                },
            )
        }
    }
    ListItem(
        headlineContent = { Text("Stereo") }, trailingContent = { Switch(isStereo, ::turn, Modifier.semantics { contentDescription = "Stereo" }, colors = koroSwitchColors()) },
        modifier = Modifier.clickable { turn(!isStereo) },
    )
    Footer("About ${(bitRate * 0.45).roundToInt()} MB an hour, for files you choose from now on.")
}

/** The entry a file is picked for. It outlives the activity, which the system can end while its own screen picks the file. */
data class Picking(val entry: String, val title: String, /** The recording it has. */ val recording: String?, val aligns: Boolean) : Serializable

/** Lets the user pick a recording for an entry and asks for its speed. Call what it gives with the entry, and whether the file is aligned at once: in a
 * book the user chooses files for several chapters first. */
@Composable
fun rememberRecordingPicker(): (Entry, Boolean) -> Unit {
    val library = LocalLibrary.current
    val context = LocalContext.current
    var picking by rememberSaveable { mutableStateOf<Picking?>(null) }
    var file by rememberSaveable { mutableStateOf<Uri?>(null) }
    val pick = rememberLauncherForActivityResult(ActivityResultContracts.OpenDocument()) { file = it }
    val (asked, uri) = picking to file
    if (asked != null && uri != null) RecordingDialog(asked, uri, close = { file = null }) { tempo ->
        file = null
        attachRecording(library, context, asked.entry, uri, tempo, if (asked.aligns) listOfNotNull(asked.recording) else null)
    }
    return { entry, aligns ->
        picking = Picking(entry.id, entry.title.ifEmpty { "Untitled" }, entry.audioHash.takeIf { entry.hasRecording }, aligns)
        pick.launch(arrayOf("audio/*", "application/ogg"))
    }
}

fun keepRecording(context: Context, uri: Uri, library: LibraryModel) {
    try {
        context.contentResolver.takePersistableUriPermission(uri, FLAG_GRANT_READ_URI_PERMISSION)
    } catch (_: SecurityException) {
        library.problem = "This provider only allows temporary access. Your text is kept. You may need to choose the recording again."
    }
}

// At library open, no recording copy from the previous process can still be running.
fun releaseUnusedRecordings(context: Context) {
    val persisted = context.contentResolver.persistedUriPermissions.filter { it.isReadPermission }.map { it.uri.toString() }.toSet()
    unusedRecordings(context.noBackupFilesDir, persisted).forEach { releaseRecording(context, Uri.parse(it)) }
}

internal fun unusedRecordings(directory: File, persisted: Set<String>): Set<String> {
    if (persisted.isEmpty()) return emptySet()
    val unused = persisted.toMutableSet()
    for (file in directory.listFiles() ?: return emptySet()) {
        if (!file.name.startsWith("draft-new-") || file.name.endsWith(".new")) continue
        val draft = try {
            DraftFile(file).read(newEntry = true) ?: return emptySet()
        } catch (_: IOException) {
            return emptySet()
        }
        unused.remove(draft.recording)
    }
    return unused
}

private fun releaseRecording(context: Context, uri: Uri) {
    try {
        context.contentResolver.releasePersistableUriPermission(uri, FLAG_GRANT_READ_URI_PERMISSION)
    } catch (_: SecurityException) {
        // A temporary grant, or one that was already revoked.
    }
}

private fun unavailable(error: Exception) =
    IOException("The recording is no longer available. Your draft is kept. Remove the recording or choose it again.", error)

suspend fun checkRecording(context: Context, uri: Uri) = withContext(Dispatchers.IO) {
    try {
        context.contentResolver.openInputStream(uri)?.use { } ?: throw IOException()
    } catch (error: IOException) {
        throw unavailable(error)
    } catch (error: SecurityException) {
        throw unavailable(error)
    } catch (error: IllegalArgumentException) {
        throw unavailable(error)
    }
}

fun attachRecording(
    library: LibraryModel, context: Context, entry: String, uri: Uri, tempo: Double, agreed: List<String>?, fromDraft: Boolean = false,
) {
    library.chooseRecording(
        entry, RecordingSettings(context).format(tempo), agreed,
        File(context.cacheDir, "${UUID.randomUUID()}.recording"),
        fromDraft = fromDraft,
    ) {
        // The copy, and the library copies it once more, with what it wants for safety.
        val needed = documentSize(context, uri)?.let { size -> size * 5 / 2 }
        if (needed != null && needed.toULong() > freeSpace(context, context.cacheDir)) {
            throw IOException("Not enough space: ${Formatter.formatFileSize(context, needed)} are needed")
        }
        fetchDocument(context, uri, it)
    }
}

@Composable
fun RecordingDialog(asked: Picking, uri: Uri, close: () -> Unit, choose: (Double) -> Unit) {
    val context = LocalContext.current
    val name by produceState("", uri) {
        // What cannot be named is told when it cannot be read.
        value = withContext(Dispatchers.IO) { try { documentName(context, uri) } catch (_: RuntimeException) { null } }.orEmpty()
    }
    var share by rememberSaveable { mutableFloatStateOf(1f) }
    var losing by remember { mutableStateOf(false) }
    // Exact, as the user reads it.
    val tempo = (share * 20).roundToInt() / 20.0
    if (losing) {
        AskToLoseRecordings(1, close) { choose(tempo) }
        return
    }
    AlertDialog(
        onDismissRequest = close,
        confirmButton = {
            TextButton({ if (asked.aligns && asked.recording != null) losing = true else choose(tempo) }) { Text(if (asked.aligns) "Align" else "Choose") }
        },
        dismissButton = { TextButton(close) { Text("Cancel") } },
        title = { Text(asked.title) },
        text = {
            Column {
                Text(name)
                Row(verticalAlignment = Alignment.CenterVertically) {
                    Slider(share, { share = it }, Modifier.weight(1f).semantics { contentDescription = "Speed" }, valueRange = 0.5f..2f, steps = 29, colors = koroSliderColors())
                    Text(String.format(Locale.ROOT, "%.2f×", tempo))
                }
                Text("The audio is kept with this speed, at the same pitch.", style = MaterialTheme.typography.bodySmall)
            }
        },
    )
}

/** Copies a document of another app and returns its name. Both can take long, and the other app can refuse. */
fun fetchDocument(context: Context, uri: Uri, copy: File): String? {
    copyDocument(context, uri, copy)
    return try { documentName(context, uri) } catch (_: RuntimeException) { null }
}

fun copyDocument(context: Context, uri: Uri, copy: File) {
    try {
        val source = context.contentResolver.openInputStream(uri) ?: throw IOException("The file cannot be read")
        source.use { from -> copy.outputStream().use(from::copyTo) }
    } catch (error: RuntimeException) {
        // Such as a SecurityException, when there is no right to read it.
        throw IOException("The file cannot be read", error)
    }
}

/** What the user knows a document by. */
fun documentName(context: Context, uri: Uri): String? =
    if (uri.scheme != "content") uri.lastPathSegment
    else context.contentResolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME), null, null, null)?.use {
        if (it.moveToFirst()) it.getString(0) else null
    }

/** Not every app says it. */
private fun documentSize(context: Context, uri: Uri): Long? = try {
    context.contentResolver.query(uri, arrayOf(OpenableColumns.SIZE), null, null, null)?.use {
        if (it.moveToFirst() && !it.isNull(0)) it.getLong(0) else null
    }
} catch (_: RuntimeException) {
    null
}

/** Before recordings are replaced, which may be the only copies. */
@Composable
fun AskToLoseRecordings(count: Int, close: () -> Unit, replace: () -> Unit) = AlertDialog(
    onDismissRequest = close,
    confirmButton = {
        TextButton({ close(); replace() }) {
            Text(if (count == 1) "Replace recording" else "Replace recordings", color = MaterialTheme.colorScheme.error)
        }
    },
    dismissButton = { TextButton(close) { Text("Cancel") } },
    title = { Text(if (count == 1) "Replace your recording?" else "Replace $count of your recordings?") },
    text = {
        Text(
            if (count == 1) "It is deleted once the new audio is ready. Koro cannot bring it back."
            else "Each is deleted once its new audio is ready. Koro cannot bring them back.",
        )
    },
)

/** What becomes of the chosen file that the player waits for: how far it is, or what the user can do. */
@Composable
fun WaitingRecording(held: HeldEntry, modifier: Modifier = Modifier) {
    val id = held.entry
    // Another entry must not show what this one had.
    if (held.state == PlayerState.Waiting(WaitingFor.FILE) && id != null) key(id) { AlignmentOf(id, modifier) }
}

@Composable
private fun AlignmentOf(id: String, modifier: Modifier) {
    val library = LocalLibrary.current
    val models = LocalModels.current
    var shown by remember { mutableStateOf<ChapterAudio?>(null) }
    var losing by remember { mutableStateOf<String?>(null) }
    LaunchedEffect(library.entryRevision, library.work.revision) {
        library.attempt {
            val voice = library.player.voice
            shown = try { library.work.ask { it.entryAudio(id, voice) }.audio } catch (_: LibraryException.EntryDeleted) { null }
        }
    }
    // Until it is read, and when it cannot be, only the reason is there.
    val audio = shown
    val job = audio?.job
    fun align(agreed: List<String>) = library.changeJobs { it.align(listOf(id), agreed) }
    Column(modifier.fillMaxWidth()) {
        Row(verticalAlignment = Alignment.CenterVertically) {
            Column(Modifier.weight(1f)) {
                if (job != null) JobLine(job, library.work.progress?.takeIf { it.entry == id }?.percent, isAlignment = true)
                else Text("Its recording is not aligned yet", style = MaterialTheme.typography.bodySmall)
            }
            if (job is JobState.Failed) TextButton({ library.changeJobs { it.retry(id) } }) { Text("Try again") }
            if (audio != null && job == null) TextButton({ if (audio.entry.hasRecording) losing = audio.entry.audioHash else align(listOf()) }, enabled = id !in library.work.copying) { Text("Align") }
        }
        if (models != null) MissingModels(listOf(job), models)
    }
    losing?.let { AskToLoseRecordings(1, { losing = null }) { align(listOf(it)) } }
}
