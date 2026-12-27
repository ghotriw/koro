package koro

import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.material3.Button
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.LinearProgressIndicator
import androidx.compose.material3.ListItem
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Scaffold
import androidx.compose.material3.Text
import androidx.compose.material3.TopAppBar
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import kotlin.math.roundToInt
import uniffi.koro.ContentsItem
import uniffi.koro.Entry
import uniffi.koro.Folder
import uniffi.koro.KoroLibraryInterface

/** A line of the contents. One without an entry is the title of a group. */
private class Row(val label: String, val entry: Entry?, val anchor: String?, val depth: Int)

/** `resumed` is the chapter the book is opened in. */
private class Book(val folder: Folder, val rows: List<Row>, val progress: Float, val resumed: Entry?)

private fun load(library: KoroLibraryInterface, id: String): Book {
    val folder = library.folder(id)
    val entries = library.entries(id)
    val chapters = entries.associateBy { it.id }
    var rows = rows(library.contents(id), chapters)
    if (rows.none { it.entry != null }) rows = entries.map { Row(it.title, it, null, 0) }
    val resumed = folder.readingPlace?.let { chapters[it.entry] } ?: entries.find { it.isPrimary }
    return Book(folder, rows, library.bookProgress(id).toFloat(), resumed)
}

/** The contents as rows. An item that leads nowhere stays only above items that lead somewhere. */
private fun rows(items: List<ContentsItem>, chapters: Map<String, Entry>, depth: Int = 0): List<Row> = items.flatMap { item ->
    val inside = rows(item.children, chapters, depth + 1)
    val entry = chapters[item.entry]
    if (entry == null && inside.isEmpty()) emptyList()
    else listOf(Row(item.label.ifEmpty { "Untitled" }, entry, item.anchor, depth)) + inside
}

/** A book: its cover, how much is read, "Resume", and its contents, or its chapters when it has none. */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun BookScreen(id: String, open: (Opening) -> Unit, close: () -> Unit) {
    val library = LocalLibrary.current
    var book by remember(id) { mutableStateOf<Book?>(null) }
    LaunchedEffect(id, library.revision) {
        library.attempt { book = library.ask { load(it, id) } }
    }
    Scaffold(topBar = { TopAppBar(title = {}, navigationIcon = { BackButton(close) }) }) { padding ->
        val shown = book ?: return@Scaffold
        LazyColumn(contentPadding = padding) {
            item { Header(shown) { open(Opening(id, isBook = true)) } }
            // Labels repeat, so a row is known by its place.
            items(shown.rows) { row ->
                val label = Modifier.padding(start = (row.depth * 16).dp)
                if (row.entry == null) {
                    ListItem(
                        headlineContent = {
                            Text(row.label, label, MaterialTheme.colorScheme.onSurfaceVariant, style = MaterialTheme.typography.titleSmall)
                        },
                    )
                } else {
                    ListItem(
                        headlineContent = { Text(row.label, label) },
                        trailingContent = if (row.entry.finishedAt == null) null else ({ Icon(painterResource(R.drawable.check), "Finished") }),
                        // Where the item leads, whatever place the chapter had. An auxiliary chapter opens on its own.
                        modifier = Modifier.clickable {
                            open(Opening.of(row.entry, shown.folder, Opening.Place.Chapter(row.entry.id, row.anchor)))
                        },
                    )
                }
            }
        }
    }
}

@Composable
private fun Header(book: Book, resume: () -> Unit) {
    Column(Modifier.fillMaxWidth().padding(horizontal = 24.dp).padding(bottom = 16.dp), Arrangement.spacedBy(12.dp), Alignment.CenterHorizontally) {
        Cover(book.folder.cover, 180.dp)
        Text(book.folder.name, style = MaterialTheme.typography.titleLarge, textAlign = TextAlign.Center)
        val authors = book.folder.authors
        if (authors.isNotEmpty()) Text(authors, color = MaterialTheme.colorScheme.onSurfaceVariant, textAlign = TextAlign.Center)
        LinearProgressIndicator({ book.progress }, Modifier.fillMaxWidth())
        Text("${(book.progress * 100).roundToInt()}% read", style = MaterialTheme.typography.bodySmall)
        if (book.resumed != null) Button(resume, Modifier.fillMaxWidth()) {
            Column(horizontalAlignment = Alignment.CenterHorizontally) {
                Text(if (book.folder.readingPlace == null) "Read" else "Resume")
                Text(book.resumed.title, style = MaterialTheme.typography.bodySmall, maxLines = 1, overflow = TextOverflow.Ellipsis)
            }
        }
    }
}

@Composable
fun BackButton(close: () -> Unit) {
    IconButton(close) { Icon(painterResource(R.drawable.back), "Back") }
}
