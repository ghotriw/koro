package koro

import android.content.ClipData
import androidx.compose.foundation.Canvas
import androidx.compose.foundation.Image
import androidx.compose.foundation.gestures.detectVerticalDragGestures
import androidx.compose.foundation.gestures.scrollBy
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.offset
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.LazyListState
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.material3.BottomAppBar
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Scaffold
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.TopAppBar
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.derivedStateOf
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.produceState
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.runtime.snapshotFlow
import androidx.compose.runtime.withFrameNanos
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.drawBehind
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.graphics.ImageBitmap
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.layout.onPlaced
import androidx.compose.ui.platform.ClipEntry
import androidx.compose.ui.platform.LocalClipboard
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalWindowInfo
import androidx.compose.ui.text.TextRange
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.IntOffset
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.compose.LifecycleEventEffect
import kotlin.math.roundToInt
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.collectLatest
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import uniffi.koro.FolderKind
import uniffi.koro.KoroLibrary
import uniffi.koro.Marker
import uniffi.koro.NewNote
import uniffi.koro.ReadingBlockKind

private class Opened(val title: String, val text: ReaderText, val images: Map<String, String>, val offset: Int)

/** The text of a book, or of one entry, at the place where the user left it. */
private fun open(library: KoroLibrary, id: String): Opened {
    val started = System.nanoTime()
    val book = library.folders().find { it.id == id && it.kind == FolderKind.BOOK }
    if (book == null) {
        val entry = library.entry(id)
        library.setLastEntry(id)
        val text = ReaderText(library.entryText(id))
        return Opened(entry.title, text, library.resources(entry.folder), entry.place?.toInt() ?: 0)
    }
    val source = library.bookText(id)
    log("read the text", started)
    val text = ReaderText(source)
    val offset = book.readingPlace?.let { text.offset(it.entry, it.offset.toInt()) } ?: 0
    log("opened ${text.text.length} characters, ${text.blocks.size} blocks", started)
    return Opened(book.name, text, library.resources(id), offset)
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun ReaderScreen(id: String, close: () -> Unit) {
    var opened by remember(id) { mutableStateOf<Opened?>(null) }
    LaunchedEffect(id) {
        LibraryModel.attempt { opened = LibraryModel.askInOrder { open(it, id) } }
        if (opened == null) close()
    }
    val shown = opened
    if (shown == null || shown.text.blocks.isEmpty()) {
        Box(Modifier.fillMaxSize(), Alignment.Center) {
            if (shown == null) CircularProgressIndicator() else Text("There is no text here")
        }
        return
    }
    val text = shown.text
    val list = rememberLazyListState(text.firstBlockAt(shown.offset))
    val selector = remember(text) { Selector(text, list) }
    val place = remember(text) { ReadingLine(text, list, selector) }
    KeepPlace(text, list, place, shown.offset)

    val chapter by remember(text) { derivedStateOf { text.chapterAt(place.current())?.title } }
    val clipboard = LocalClipboard.current
    val scope = rememberCoroutineScope()
    Scaffold(
        topBar = { TopAppBar(title = { Text(chapter ?: shown.title, maxLines = 1) }) },
        bottomBar = {
            val selection = text.selection
            if (selection != null) BottomAppBar {
                TextButton({
                    val clip = ClipData.newPlainText("", text.text.substring(selection.min, selection.max))
                    scope.launch { clipboard.setClipEntry(ClipEntry(clip)) }
                    text.selection = null
                }) { Text("Copy") }
                // A note belongs to one chapter.
                note(text, selection)?.let { new ->
                    TextButton({
                        LibraryModel.change { it.addNote(new) }
                        text.selection = null
                    }) { Text("Save as a note") }
                }
                TextButton({ text.selection = null }) { Text("Cancel") }
            }
        },
    ) { padding -> TextList(text, list, selector, shown.images, padding) }
}

private fun note(text: ReaderText, selection: TextRange): NewNote? {
    val (chapter, start) = text.place(selection.min) ?: return null
    if (selection.max > chapter.end.toInt()) return null
    val end = selection.max - chapter.start.toInt()
    return NewNote(chapter.entry, chapter.text ?: return null, start.toUInt(), end.toUInt(), "")
}

/** Where the reader is: the first line that is not above the top of the screen. */
class ReadingLine(private val text: ReaderText, private val list: LazyListState, private val selector: Selector) {
    fun current(): Int {
        val item = list.layoutInfo.visibleItemsInfo.firstOrNull { it.offset + it.size > 0 } ?: return 0
        val start = text.blocks[item.index].start.toInt()
        val layout = text.shown[item.index]?.layout ?: return start
        val above = -(selector.originOf(item.index) ?: return start).y
        if (above <= 0) return start
        var line = layout.getLineForVerticalPosition(above)
        // A line that is cut by a pixel or two is read.
        if (layout.getLineTop(line) < above - 2 && line + 1 < layout.lineCount) line += 1
        return start + layout.getLineStart(line)
    }

    /** Puts the line of the offset at the top. */
    suspend fun show(offset: Int) {
        val index = text.firstBlockAt(offset)
        list.scrollToItem(index)
        // The block is placed at the end of the frame.
        withFrameNanos { }
        withFrameNanos { }
        val layout = text.shown[index]?.layout ?: return
        val origin = selector.originOf(index) ?: return
        val inside = (offset - text.blocks[index].start.toInt()).coerceIn(0, layout.layoutInput.text.length)
        val line = layout.getLineForOffset(inside)
        // The start of a block shows it with the space above it.
        if (line > 0) list.scrollBy(origin.y + layout.getLineTop(line))
    }
}

/** Shows the place at the start, and saves it when the user stopped scrolling. Opening alone saves nothing. */
@Composable
private fun KeepPlace(text: ReaderText, list: LazyListState, place: ReadingLine, offset: Int) {
    var saved by remember(text) { mutableStateOf<Int?>(null) }
    fun save() {
        val now = place.current()
        if (saved == null || saved == now) return
        val (chapter, inside) = text.place(now) ?: return
        val identity = chapter.text ?: return
        val before = saved
        saved = now
        // One that was not stored is saved again at the next occasion.
        LibraryModel.change(failed = { if (saved == now) saved = before }) { it.saveReadingPlace(chapter.entry, inside.toUInt(), identity) }
    }
    LaunchedEffect(text) {
        place.show(offset)
        saved = place.current()
        snapshotFlow { list.isScrollInProgress }.collectLatest { scrolls ->
            if (!scrolls) {
                delay(400)
                save()
            }
        }
    }
    LifecycleEventEffect(Lifecycle.Event.ON_PAUSE) { save() }
    DisposableEffect(text) { onDispose { save() } }
}

@Composable
private fun TextList(text: ReaderText, list: LazyListState, selector: Selector, images: Map<String, String>, padding: PaddingValues) {
    BoxWithConstraints(Modifier.padding(padding).fillMaxSize()) {
        val height = constraints.maxHeight
        LazyColumn(Modifier.fillMaxSize().selectable(text, selector), list) {
            items(text.blocks.size, key = { it }, contentType = { text.blocks[it].kind::class }) { index ->
                Block(text, index, images)
            }
        }
        Handles(text, list, selector)
        FastScroller(text, list, height)
    }
}

@Composable
private fun Block(text: ReaderText, index: Int, images: Map<String, String>) {
    val block = text.blocks[index]
    val indent = (block.quotes.toInt() + block.lists.toInt()) * 20
    val inset = Modifier.fillMaxWidth().padding(start = (20 + indent).dp, end = 24.dp)
    val quiet = MaterialTheme.colorScheme.onSurfaceVariant
    when (val kind = block.kind) {
        is ReadingBlockKind.Image -> Picture(images[kind.resource], kind.description, inset)
        is ReadingBlockKind.SceneBreak -> Text("* * *", inset.padding(vertical = 16.dp), quiet, textAlign = TextAlign.Center)
        is ReadingBlockKind.Unreadable -> Text("This chapter cannot be opened", inset.padding(vertical = 16.dp), quiet)
        else -> {
            val link = MaterialTheme.colorScheme.primary
            val styled = remember(block, link) { text.styled(index, link) }
            val level = (kind as? ReadingBlockKind.Heading)?.level?.toInt()
            val size = if (level == null) 18 else (30 - 2 * level).coerceAtLeast(18)
            val color = if (block.quotes > 0u) quiet else MaterialTheme.colorScheme.onSurface
            val highlight = MaterialTheme.colorScheme.primary.copy(alpha = 0.3f)
            DisposableEffect(index) { onDispose { text.shown.remove(index) } }
            Row(inset.padding(top = if (level == null) 0.dp else 24.dp, bottom = if (text.isUnfinished(index)) 0.dp else 10.dp)) {
                if (block.marker is Marker.Bullet) Text("•", Modifier.width(16.dp).offset((-2).dp), color, fontSize = 18.sp)
                Text(
                    styled,
                    Modifier.onPlaced { text.shown[index]?.coordinates = it }.drawBehind { drawSelection(text, index, highlight) },
                    color,
                    fontSize = size.sp,
                    lineHeight = (size * 1.4).sp,
                    fontFamily = FontFamily.Serif,
                    fontWeight = if (level == null) null else FontWeight.Bold,
                    onTextLayout = { layout ->
                        // The same block laid out again stays where it is.
                        text.shown[index] = ShownBlock(layout).also { it.coordinates = text.shown[index]?.coordinates }
                    },
                )
            }
        }
    }
}

@Composable
private fun Picture(path: String?, description: String?, modifier: Modifier) {
    val width = LocalWindowInfo.current.containerSize.width
    var isRead by remember(path) { mutableStateOf(false) }
    val image by produceState<ImageBitmap?>(null, path, width) {
        value = withContext(Dispatchers.IO) { path?.let { decodeImage(it, width)?.asImageBitmap() } }
        isRead = true
    }
    when (val shown = image) {
        // A height of its own until it is read.
        null -> Box(modifier.size(200.dp), Alignment.Center) { if (isRead) Text(description ?: "Image") }
        else -> Image(shown, description, modifier.padding(vertical = 12.dp), contentScale = ContentScale.Inside)
    }
}

/** A thumb at the edge, at the share of the text that is read. It moves through the text and not through pixels: how high
 * the rest of the book is, nobody knows. */
@Composable
private fun FastScroller(text: ReaderText, list: LazyListState, height: Int) {
    val scope = rememberCoroutineScope()
    val thumb = with(LocalDensity.current) { 48.dp.toPx() }
    val track = (height - thumb).coerceAtLeast(1f)
    val share by remember(text) {
        derivedStateOf { text.blocks[list.firstVisibleItemIndex].start.toFloat() / text.text.length.coerceAtLeast(1) }
    }
    var dragged by remember { mutableStateOf<Float?>(null) }
    val color = MaterialTheme.colorScheme.primary.copy(alpha = 0.5f)
    Box(Modifier.fillMaxSize()) {
        Canvas(
            Modifier.align(Alignment.TopEnd).offset { IntOffset(0, ((dragged ?: share) * track).roundToInt()) }
                .size(20.dp, 48.dp)
                .pointerInput(text, track) {
                    detectVerticalDragGestures(
                        onDragStart = { dragged = share },
                        onDragEnd = { dragged = null },
                        onDragCancel = { dragged = null },
                    ) { change, amount ->
                        change.consume()
                        val target = ((dragged ?: share) + amount / track).coerceIn(0f, 1f)
                        dragged = target
                        scope.launch { list.scrollToItem(text.firstBlockAt((target * (text.text.length - 1)).toInt())) }
                    }
                }
        ) { drawRect(color, Offset(size.width - 6.dp.toPx(), 0f), size.copy(width = 4.dp.toPx())) }
    }
}
