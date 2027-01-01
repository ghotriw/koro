package koro

import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.lazy.staggeredgrid.LazyVerticalStaggeredGrid
import androidx.compose.foundation.lazy.staggeredgrid.StaggeredGridCells
import androidx.compose.foundation.lazy.staggeredgrid.StaggeredGridItemSpan
import androidx.compose.foundation.lazy.staggeredgrid.items
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.ExtendedFloatingActionButton
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.LinearProgressIndicator
import androidx.compose.material3.ListItem
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Scaffold
import androidx.compose.material3.Text
import androidx.compose.material3.TopAppBar
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.produceState
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.ImageBitmap
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import uniffi.koro.Entry
import uniffi.koro.Folder
import uniffi.koro.FolderKind

/** What is in a folder, or at the top. */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun LibraryScreen(folderId: String?, open: (Route) -> Unit, close: () -> Unit) {
    val library = LocalLibrary.current
    val importer = LocalImporter.current
    val folders = library.folders
    val folder = folders?.find { it.id == folderId }
    var entries by remember(folderId) { mutableStateOf(listOf<Entry>()) }
    var editing by rememberSaveable { mutableStateOf<String?>(null) }
    LaunchedEffect(folderId, library.entryRevision, folder != null, editing) {
        if (folderId != null && editing == null) library.attempt {
            try {
                entries = library.ask { it.entries(folderId) }
            } catch (_: uniffi.koro.LibraryException.FolderDeleted) {
                close()
            }
        }
    }
    DisposableEffect(library) {
        library.showsList(true)
        onDispose { library.showsList(false) }
    }
    val pick = rememberLauncherForActivityResult(ActivityResultContracts.OpenDocument()) { uri ->
        if (uri != null) importer.importBook(uri, folderId)
    }
    var adding by rememberSaveable { mutableStateOf(false) }
    var notes by rememberSaveable { mutableStateOf(false) }
    val context = androidx.compose.ui.platform.LocalContext.current.applicationContext
    val files = rememberLauncherForActivityResult(ActivityResultContracts.OpenMultipleDocuments()) { selected ->
        if (folderId != null) library.importTexts(folderId, context.cacheDir, selected.map { uri ->
            TextDocument(uri.lastPathSegment ?: "Text.txt", {
                try { documentName(context, uri) } catch (_: RuntimeException) { null }
            }) { copyDocument(context, uri, it) }
        })
    }
    if (adding) FolderEditor(null, folderId) { adding = false }
    if (folderId != null) editing?.let { EntryEditor(folderId, it.ifEmpty { null }) { editing = null } }
    if (notes) NotesSheet(null, true, null, { notes = false }, openAll = { notes = false; open(it) }) {}
    Scaffold(
        topBar = {
            TopAppBar(
                title = { Text(folder?.name ?: "Koro") },
                navigationIcon = { if (folderId != null) BackButton(close) },
                actions = {
                    if (folderId == null) IconButton({ notes = true }) { Icon(painterResource(R.drawable.note), "Notes") }
                    Actions("Add") { choose ->
                        Action("New folder") { choose { adding = true } }
                        if (folderId != null) {
                            Action("New entry") { choose { editing = "" } }
                            Action("Add text files…") { choose { files.launch(arrayOf("text/*", "application/octet-stream")) } }
                        }
                    }
                    if (folderId == null) IconButton({ open(SettingsRoute) }) { Icon(painterResource(R.drawable.settings), "Settings") }
                },
            )
        },
        floatingActionButton = {
            ExtendedFloatingActionButton({ pick.launch(arrayOf("application/epub+zip")) }) { Text("Import a book") }
        },
    ) { padding ->
        Box(Modifier.padding(padding).fillMaxSize()) {
            val children = remember(folders, folderId) { folders.orEmpty().filter { it.parent == folderId } }
            LazyVerticalStaggeredGrid(
                columns = StaggeredGridCells.Adaptive(150.dp),
                horizontalArrangement = Arrangement.spacedBy(16.dp),
                contentPadding = PaddingValues(start = 16.dp, end = 16.dp, top = 16.dp, bottom = 100.dp),
            ) {
                items(children, key = { it.id }) { item ->
                    FolderActions(item) { menu ->
                        FolderTile(item, menu) { open(FolderRoute(item.id, item.kind == FolderKind.BOOK)) }
                    }
                }
                items(entries, key = { it.id }, span = { StaggeredGridItemSpan.FullLine }) { entry ->
                    ListItem(headlineContent = { Text(entry.title) },
                        leadingContent = if (entry.finishedAt == null) null else ({ Icon(painterResource(R.drawable.check), "Finished") }),
                        trailingContent = { EntryActions(entry, entries) { editing = entry.id } },
                        modifier = Modifier.padding(bottom = 8.dp).clip(RoundedCornerShape(12.dp))
                            .clickable { open(Opening(entry.id, isBook = false)) })
                }
            }
            importer.progress?.let { progress ->
                ListItem(
                    headlineContent = { Text(progress.step) },
                    supportingContent = { LinearProgressIndicator({ progress.share }, Modifier.fillMaxWidth(), color = koroAccent) },
                    modifier = Modifier.align(Alignment.BottomCenter).padding(bottom = 88.dp),
                )
            }
        }
    }
}

val Folder.authors: String get() = credits.filter { it.role == "author" }.joinToString { it.name }

@Composable
fun Cover(path: String?, size: Dp, height: Dp = size) {
    val width = with(LocalDensity.current) { size.roundToPx() }
    val image by produceState<ImageBitmap?>(null, path, width) {
        value = withContext(Dispatchers.IO) { path?.let { decodeImage(it, width) }?.asImageBitmap() }
    }
    val shape = Modifier.size(size, height).clip(RoundedCornerShape(6.dp))
    when (val shown = image) {
        null -> Box(shape.background(MaterialTheme.colorScheme.surfaceVariant))
        else -> Image(shown, null, shape, contentScale = if (height == size) ContentScale.Crop else ContentScale.Fit)
    }
}
