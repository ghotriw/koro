package koro

import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.Button
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.LinearProgressIndicator
import androidx.compose.material3.ListItem
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.ModalBottomSheet
import androidx.compose.material3.Scaffold
import androidx.compose.material3.Text
import androidx.compose.material3.TopAppBar
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import kotlin.math.roundToInt
import uniffi.koro.BookPage

/** A book: its cover, how much is read, "Resume", and its contents, or its chapters when it has none. */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun BookScreen(id: String, open: (Opening) -> Unit, openAudio: () -> Unit, close: () -> Unit) {
    val library = LocalLibrary.current
    var book by remember(id) { mutableStateOf<BookPage?>(null) }
    LaunchedEffect(id, library.revision) {
        library.attempt {
            try {
                book = library.ask { it.book(id) }
            } catch (_: uniffi.koro.LibraryException.FolderDeleted) {
                close()
            }
        }
    }
    Scaffold(topBar = { TopAppBar(
            title = {}, navigationIcon = { BackButton(close) },
            actions = {
                IconButton(openAudio) { Icon(painterResource(R.drawable.audio), "Audio") }
                book?.let { FolderActions(it.folder) }
            },
        ) }) { padding ->
        val shown = book ?: return@Scaffold
        LazyColumn(Modifier.padding(padding)) {
            item { Header(shown) { open(Opening(id, isBook = true)) } }
            // Labels repeat, so a row is known by its place.
            items(shown.rows) { row ->
                val label = Modifier.padding(start = (row.depth.toInt() * 16).dp)
                val text = row.label.ifEmpty { "Untitled" }
                val entry = row.chapter?.let { shown.chapters[it.toInt()] }
                if (entry == null) {
                    ListItem(
                        headlineContent = {
                            Text(text, label, MaterialTheme.colorScheme.onSurfaceVariant, style = MaterialTheme.typography.titleSmall)
                        },
                    )
                } else {
                    ListItem(
                        headlineContent = { Text(text, label) },
                        trailingContent = {
                            Row(verticalAlignment = Alignment.CenterVertically) {
                                if (entry.finishedAt != null) Icon(painterResource(R.drawable.check), "Finished")
                                Actions("Actions for $text") { FinishedAction(entry, it) }
                            }
                        },
                        // Where the item leads, whatever place the chapter had. An auxiliary chapter opens on its own.
                        modifier = Modifier.clickable {
                            open(Opening.of(entry, Opening.Place.Chapter(entry.id, row.anchor)))
                        },
                    )
                }
            }
        }
    }
}

@Composable
private fun Header(book: BookPage, resume: () -> Unit) {
    Column(Modifier.fillMaxWidth().padding(16.dp), Arrangement.spacedBy(16.dp)) {
        Row(
            Modifier.fillMaxWidth(),
            horizontalArrangement = Arrangement.spacedBy(20.dp),
            verticalAlignment = Alignment.CenterVertically,
        ) {
            Cover(book.folder.cover, 116.dp, 174.dp)
            Column(Modifier.weight(1f), Arrangement.spacedBy(8.dp)) {
                Text(book.folder.name, style = MaterialTheme.typography.titleLarge)
                val authors = book.folder.authors
                if (authors.isNotEmpty()) Text(authors, color = MaterialTheme.colorScheme.onSurfaceVariant)
                book.folder.description?.takeIf { it.isNotBlank() }?.let { BookDescription(it) }
                LinearProgressIndicator(
                    { book.progress.toFloat() },
                    Modifier.fillMaxWidth().padding(top = 8.dp),
                    color = koroAccent,
                    trackColor = MaterialTheme.colorScheme.onSurface.copy(alpha = 0.18f),
                    drawStopIndicator = {},
                )
                Text("${(book.progress * 100).roundToInt()}% read", style = MaterialTheme.typography.bodySmall)
            }
        }
        val resumed = book.resumed?.let { book.chapters[it.toInt()] }
        if (resumed != null) Button(resume, Modifier.fillMaxWidth(), colors = koroButtonColors()) {
            Column(horizontalAlignment = Alignment.CenterHorizontally) {
                Text(if (book.folder.readingPlace == null) "Read" else "Resume")
                Text(resumed.title, style = MaterialTheme.typography.bodySmall, maxLines = 1, overflow = TextOverflow.Ellipsis)
            }
        }
    }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun BookDescription(text: String) {
    var truncated by remember(text) { mutableStateOf(false) }
    var expanded by rememberSaveable(text) { mutableStateOf(false) }
    Text(
        text,
        modifier = if (truncated) Modifier.clickable(onClickLabel = "Show full description") { expanded = true } else Modifier,
        style = MaterialTheme.typography.bodyMedium,
        maxLines = 3,
        overflow = TextOverflow.Ellipsis,
        onTextLayout = { truncated = it.hasVisualOverflow },
    )
    if (expanded) ModalBottomSheet(onDismissRequest = { expanded = false }) {
        Text(
            text,
            Modifier.fillMaxWidth().verticalScroll(rememberScrollState()).padding(horizontal = 24.dp).padding(bottom = 24.dp),
            style = MaterialTheme.typography.bodyLarge,
        )
    }
}

@Composable
fun BackButton(close: () -> Unit) {
    IconButton(close) { Icon(painterResource(R.drawable.back), "Back") }
}
