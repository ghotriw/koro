package koro

import android.content.Context
import android.graphics.BitmapFactory
import android.net.Uri
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts.OpenDocument
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ColumnScope
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Checkbox
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import java.io.Serializable
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.ImageBitmap
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.selected
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.dp
import java.io.File
import java.io.IOException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import uniffi.koro.Contents
import uniffi.koro.CoverChange
import uniffi.koro.Folder
import uniffi.koro.FolderKind
import uniffi.koro.FolderProperties

@Composable
fun Actions(label: String, anchor: (@Composable (() -> Unit) -> Unit)? = null, items: @Composable ((() -> Unit) -> Unit) -> Unit) {
    var expanded by remember { mutableStateOf(false) }
    Box {
        if (anchor != null) anchor { expanded = true }
        else IconButton({ expanded = true }) { Icon(painterResource(R.drawable.more), label) }
        DropdownMenu(expanded, { expanded = false }) {
            items { action ->
                expanded = false
                action()
            }
        }
    }
}

@Composable
fun Action(name: String, run: () -> Unit) = DropdownMenuItem({ Text(name) }, run)

@Composable
fun Question(title: String, cancel: () -> Unit, message: String? = null, cancelTitle: String = "Cancel", choices: @Composable ColumnScope.() -> Unit) {
    AlertDialog(onDismissRequest = cancel, title = { Text(title) }, text = message?.let { { Text(it) } },
        confirmButton = { Column(content = choices) },
        dismissButton = { TextButton(cancel) { Text(cancelTitle) } })
}

/** What goes with a folder that is deleted. */
private val Contents.warning: String get() {
    val parts = listOf(Triple(folders, "folder", "folders"), Triple(books, "book", "books"), Triple(entries, "entry", "entries"))
        .filter { it.first > 0u }.map { (count, one, many) -> "$count ${if (count == 1u) one else many}" }
    val list = if (parts.size < 3) parts.joinToString(" and ") else "${parts.dropLast(1).joinToString()}, and ${parts.last()}"
    return (if (parts.isEmpty()) "" else "With $list in it. ") + "This cannot be undone."
}

/** The choice of a question that deletes something. */
@Composable
fun DeletingChoice(name: String, run: () -> Unit) = TextButton(run) { Text(name, color = MaterialTheme.colorScheme.error) }

fun destinations(folders: List<Folder>, moving: String?) = buildList<Pair<Folder, Int>> {
    val children = folders.filter { it.kind == FolderKind.COLLECTION && it.id != moving }.groupBy { it.parent }
    fun visit(parent: String?, depth: Int) {
        for (folder in children[parent].orEmpty()) {
            add(folder to depth)
            visit(folder.id, depth + 1)
        }
    }
    visit(null, 0)
}

@Composable
fun Move(name: String, current: String?, moving: String?, close: () -> Unit, move: (String?) -> Unit) {
    val places = destinations(LocalLibrary.current.folders.orEmpty(), moving)
    Question("Move “$name” to…", close) {
        Column(Modifier.heightIn(max = 360.dp).verticalScroll(rememberScrollState())) {
            if (moving != null) TextButton({ move(null); close() }, enabled = current != null) { Text("Library") }
            if (moving == null && places.none { it.first.id != current }) Text("No other folder")
            for ((folder, depth) in places) {
                TextButton({ move(folder.id); close() }, Modifier.padding(start = (depth * 12).dp), enabled = folder.id != current) {
                    Text(folder.name)
                }
            }
        }
    }
}

/** The expected values go through the document picker with the editor, even when the folder changes. */
data class FolderStart(val id: String, val name: String, val icon: String, val continuous: Boolean) : Serializable {
    constructor(folder: Folder) : this(folder.id, folder.name, folder.icon, folder.continuousPlayback)
    fun properties() = FolderProperties(name, icon, continuous)
}

@Composable
fun FolderActions(folder: Folder, anchor: (@Composable (() -> Unit) -> Unit)? = null) {
    val library = LocalLibrary.current
    var edit by rememberSaveable(folder.id) { mutableStateOf<FolderStart?>(null) }
    var delete by remember { mutableStateOf<Folder?>(null) }
    var move by remember { mutableStateOf(false) }
    Actions("Actions for ${folder.name}", anchor) { choose ->
        Action("Edit") { choose { edit = FolderStart(folder) } }
        Action("Move to…") { choose { move = true } }
        Action("Delete") { choose { delete = folder } }
    }
    edit?.let { FolderEditor(folder, folder.parent, it) { edit = null } }
    if (move) Move(folder.name, folder.parent, folder.id, { move = false }) { parent ->
        library.change { it.moveFolder(folder.id, parent) }
    }
    delete?.let { asked ->
        Question(
            "Delete “${asked.name}”?", { delete = null },
            asked.contents.warning,
        ) {
            DeletingChoice("Delete") {
                delete = null
                library.change { it.deleteFolder(asked.id, asked.members) }
            }
        }
    }
}

/** The picture at [uri] as the library keeps it. */
private suspend fun prepareCover(context: Context, uri: Uri, book: Boolean): ByteArray? = withContext(Dispatchers.IO) {
    val file = File.createTempFile("cover", ".tmp", context.cacheDir)
    try {
        copyDocument(context, uri, file)
        if (book) makeBookCover(file.path) else makeCover(file.path)
    } finally {
        file.delete()
    }
}

/**
 * The picture the user chose, made once for the preview and for Save: reading it again can take another download. Save can
 * outlive the editor, so neither waits for work that ends with the other. What failed is tried again.
 */
class ChosenCover(private val make: suspend () -> ByteArray?) {
    private val one = Mutex()
    private var made: ByteArray? = null

    suspend fun bytes(): ByteArray = one.withLock { made ?: make()?.also { made = it } } ?: throw IOException("Cannot read cover")
}

/** What the library will show. Its words are those of the fields below, so it is not read out. */
@Composable
private fun FolderPreview(name: String, path: String?, chosen: ChosenCover?, icon: String, folder: Folder?) {
    val book = folder?.kind == FolderKind.BOOK
    val modifier = Modifier.width(150.dp).clearAndSetSemantics {}
    if (chosen == null) {
        FolderCover(name, path, icon, book, folder?.authors.orEmpty(), folder?.itemCount ?: 0u, modifier)
        return
    }
    var picture by remember(chosen) { mutableStateOf<ImageBitmap?>(null) }
    LaunchedEffect(chosen) {
        // One that cannot be read is said when the folder is saved.
        picture = try {
            val bytes = chosen.bytes()
            withContext(Dispatchers.IO) { BitmapFactory.decodeByteArray(bytes, 0, bytes.size)?.asImageBitmap() }
        } catch (_: IOException) {
            null
        } catch (_: SecurityException) {
            null
        }
    }
    Box(modifier) { FolderArt(name, picture, icon, book, "", folder?.itemCount ?: 0u, waiting = picture == null) }
}

@Composable
fun FolderEditor(folder: Folder?, parent: String?, original: FolderStart? = null, close: () -> Unit) {
    val library = LocalLibrary.current
    val context = LocalContext.current.applicationContext
    val operation = editorSave(close)
    if (operation.done) return
    var name by rememberSaveable { mutableStateOf(original?.name.orEmpty()) }
    var icon by rememberSaveable { mutableStateOf(original?.icon ?: folderIcons.first().name) }
    var continuous by rememberSaveable { mutableStateOf(original?.continuous ?: true) }
    var image by rememberSaveable { mutableStateOf<android.net.Uri?>(null) }
    var remove by rememberSaveable { mutableStateOf(false) }
    val pick = rememberLauncherForActivityResult(OpenDocument()) { if (it != null) { image = it; remove = false } }
    val busy = operation.busy
    val book = folder?.kind == FolderKind.BOOK
    val chosenCover = remember(image) { image?.let { ChosenCover { prepareCover(context, it, book) } } }
    // A name that was not changed keeps its spaces.
    val savedName = if (name == original?.name) name else name.trim()
    AlertDialog(onDismissRequest = { if (!busy) close() }, text = {
        Column(Modifier.verticalScroll(rememberScrollState())) {
            Box(Modifier.fillMaxWidth().padding(bottom = 16.dp), contentAlignment = Alignment.Center) {
                FolderPreview(savedName, folder?.cover.takeIf { !remove }, chosenCover, icon, folder)
            }
            OutlinedTextField(name, { name = it }, label = { Text("Name") }, enabled = !busy)
            Row(verticalAlignment = Alignment.CenterVertically) {
                Checkbox(continuous, { continuous = it }, enabled = !busy, colors = koroCheckboxColors())
                Text("Continuous playback")
            }
            Text("When an entry ends, the next one in the folder starts.")
            if (!book) {
                for (row in folderIcons.chunked(4)) Row {
                    for (choice in row) {
                        val chosen = icon == choice.name
                        Box(Modifier.weight(1f), contentAlignment = Alignment.Center) {
                            IconButton({ icon = choice.name }, Modifier.semantics { selected = chosen }, enabled = !busy) {
                                Icon(painterResource(choice.image), choice.label,
                                    tint = if (chosen) koroAccent else MaterialTheme.colorScheme.onSurfaceVariant)
                            }
                        }
                    }
                }
            }
            TextButton({ pick.launch(arrayOf("image/*")) }, enabled = !busy) { Text(if (image == null) "Choose cover…" else "Change selected cover…") }
            if (!remove && (image != null || folder?.cover != null)) TextButton({ image = null; remove = true }, enabled = !busy) { Text("Remove cover") }
        }
    }, dismissButton = { TextButton(close, enabled = !busy) { Text("Cancel") } }, confirmButton = {
        TextButton({
            val properties = FolderProperties(savedName, icon, continuous)
            val cover = chosenCover
            val removed = remove
            operation.run {
                val bytes = cover?.bytes()
                library.askInOrder { core ->
                    if (original == null) core.addFolder(properties, bytes, parent)
                    else core.changeFolder(original.id, original.properties(),
                        properties, if (removed) CoverChange.Remove else bytes?.let { CoverChange.Set(it) })
                }
            }
        }, enabled = !busy && name.isNotBlank()) { Text("Save") }
    })
}
