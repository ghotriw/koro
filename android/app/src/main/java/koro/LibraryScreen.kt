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
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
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
    LaunchedEffect(folderId, library.entryRevision) {
        if (folderId != null) library.attempt { entries = library.ask { it.entries(folderId) } }
    }
    DisposableEffect(library) {
        library.showsList(true)
        onDispose { library.showsList(false) }
    }
    val pick = rememberLauncherForActivityResult(ActivityResultContracts.OpenDocument()) { uri ->
        if (uri != null) importer.importBook(uri, folderId)
    }
    Scaffold(
        topBar = {
            TopAppBar(
                title = { Text(folder?.name ?: "Koro") },
                navigationIcon = { if (folderId != null) BackButton(close) },
                actions = {
                    if (folderId == null) IconButton({ open(SettingsRoute) }) { Icon(painterResource(R.drawable.settings), "Settings") }
                },
            )
        },
        floatingActionButton = {
            ExtendedFloatingActionButton({ pick.launch(arrayOf("application/epub+zip")) }) { Text("Import a book") }
        },
    ) { padding ->
        Box(Modifier.padding(padding).fillMaxSize()) {
            LazyColumn {
                items(folders.orEmpty().filter { it.parent == folderId }, key = { it.id }) { item ->
                    ListItem(
                        headlineContent = { Text(item.name) },
                        supportingContent = { Text(about(item)) },
                        leadingContent = { Cover(item.cover, 48.dp) },
                        modifier = Modifier.clickable { open(FolderRoute(item.id)) },
                    )
                }
                items(entries, key = { it.id }) { entry ->
                    ListItem(headlineContent = { Text(entry.title) }, modifier = Modifier.clickable { open(Opening(entry.id, isBook = false)) })
                }
            }
            importer.progress?.let { progress ->
                ListItem(
                    headlineContent = { Text(progress.step) },
                    supportingContent = { LinearProgressIndicator({ progress.share }, Modifier.fillMaxWidth()) },
                    modifier = Modifier.align(Alignment.BottomCenter).padding(bottom = 88.dp),
                )
            }
        }
    }
}

private fun about(folder: Folder): String =
    if (folder.kind == FolderKind.BOOK) folder.authors else "${folder.itemCount} items"

val Folder.authors: String get() = credits.filter { it.role == "author" }.joinToString { it.name }

@Composable
fun Cover(path: String?, size: Dp) {
    val width = with(LocalDensity.current) { size.roundToPx() }
    val image by produceState<ImageBitmap?>(null, path, width) {
        value = withContext(Dispatchers.IO) { path?.let { decodeImage(it, width) }?.asImageBitmap() }
    }
    val shape = Modifier.size(size).clip(RoundedCornerShape(6.dp))
    when (val shown = image) {
        null -> Box(shape.background(MaterialTheme.colorScheme.surfaceVariant))
        else -> Image(shown, null, shape, contentScale = ContentScale.Crop)
    }
}
