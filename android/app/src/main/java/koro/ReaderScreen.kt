package koro

import android.content.ActivityNotFoundException
import android.content.ClipData
import android.content.Context
import android.content.Intent
import androidx.compose.foundation.Canvas
import androidx.compose.foundation.Image
import androidx.compose.foundation.clickable
import androidx.compose.foundation.gestures.detectVerticalDragGestures
import androidx.compose.foundation.gestures.scrollBy
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Column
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
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.BottomAppBar
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.ExtendedFloatingActionButton
import androidx.compose.material3.FabPosition
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.ListItem
import androidx.compose.material3.ListItemDefaults
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.ModalBottomSheet
import androidx.compose.material3.Scaffold
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.TopAppBar
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.MutableState
import androidx.compose.runtime.derivedStateOf
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.produceState
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.runtime.snapshotFlow
import androidx.compose.runtime.withFrameNanos
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.drawBehind
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.ImageBitmap
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.layout.onPlaced
import androidx.compose.ui.platform.ClipEntry
import androidx.compose.ui.platform.LocalClipboard
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalWindowInfo
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.semantics.CustomAccessibilityAction
import androidx.compose.ui.semantics.customActions
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.TextRange
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.IntOffset
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.core.net.toUri
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.compose.LifecycleEventEffect
import kotlin.math.roundToInt
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.cancelAndJoin
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.collectLatest
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import uniffi.koro.KoroLibrary
import uniffi.koro.Marker
import uniffi.koro.NewNote
import uniffi.koro.ReadingBlockKind
import uniffi.koro.ReadingChapter
import uniffi.koro.ReadingSpan
import uniffi.koro.TextTarget

private class Opened(val title: String, val text: ReaderText, val images: Map<String, String>, val offset: Int)

/** The text of a book, or of one entry. `left` is where it was when this reader was on the screen before. */
private fun load(library: KoroLibrary, opening: Opening, left: Int?): Opened {
    val started = System.nanoTime()
    val title: String
    val folder: String
    val text: ReaderText
    val saved: Int?
    if (opening.isBook) {
        val book = library.folder(opening.id)
        title = book.name
        folder = book.id
        text = ReaderText(library.bookText(book.id))
        saved = book.readingPlace?.let { text.offset(it.entry, it.offset.toInt()) }
    } else {
        val entry = library.entry(opening.id)
        library.setLastEntry(entry.id)
        title = entry.title
        folder = entry.folder
        text = ReaderText(library.entryText(entry.id))
        saved = entry.place?.toInt()
    }
    val offset = left ?: when (val place = opening.place) {
        Opening.Place.Saved -> saved
        is Opening.Place.Chapter ->
            text.offset(place.entry, place.anchor?.let { library.anchorOffset(place.entry, it).toInt() } ?: 0)
        is Opening.Place.Link -> text.offset(place.entry, place.offset)
    }
    log("opened ${text.text.length} characters, ${text.blocks.size} blocks", started)
    return Opened(title, text, library.resources(folder), (offset ?: 0).coerceIn(0, text.text.length))
}

@Composable
fun ReaderScreen(opening: Opening, open: (Opening) -> Unit, close: () -> Unit) {
    val left = rememberSaveable { mutableStateOf<Int?>(null) }
    val origin = rememberSaveable { mutableStateOf<Int?>(null) }
    var opened by remember { mutableStateOf<Opened?>(null) }
    LaunchedEffect(opening) {
        LibraryModel.attempt { opened = LibraryModel.askInOrder { load(it, opening, left.value) } }
        if (opened == null) close()
    }
    val shown = opened
    if (shown == null || shown.text.blocks.isEmpty()) {
        Box(Modifier.fillMaxSize(), Alignment.Center) {
            if (shown == null) CircularProgressIndicator() else Text("There is no text here")
        }
        return
    }
    Reader(shown, opening.isBook, left, origin, open, close)
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
private fun Reader(
    shown: Opened, isBook: Boolean, left: MutableState<Int?>, origin: MutableState<Int?>, open: (Opening) -> Unit, close: () -> Unit,
) {
    val text = shown.text
    val list = rememberLazyListState(text.firstBlockAt(shown.offset))
    val selector = remember(text) { Selector(text, list) }
    val line = remember(text) { ReadingLine(text, list, selector) }
    val place = remember(text) { ReadingPosition(text, line, left, origin) }
    KeepPlace(list, place, shown.offset)

    val chapter by remember(text) { derivedStateOf { text.chapterAt(line.current()) } }
    val clipboard = LocalClipboard.current
    val scope = rememberCoroutineScope()
    val context = LocalContext.current
    var note by remember { mutableStateOf<TextTarget.Note?>(null) }
    var showsChapters by remember { mutableStateOf(false) }
    var moving by remember { mutableStateOf<Job?>(null) }
    /** One move at a time: the last one the user chose. */
    fun move(work: suspend () -> Unit) {
        val before = moving
        moving = scope.launch {
            before?.cancelAndJoin()
            work()
        }
    }
    fun follow(link: ReadingSpan) {
        // A second tap on the link would take its target for the place the user came from.
        if (moving?.isActive == true) return
        val (from, inside) = text.place(link.start.toInt()) ?: return
        move {
            LibraryModel.attempt {
                when (val target = LibraryModel.ask { it.targetAt(from.entry, inside.toUInt()) }) {
                    is TextTarget.Url -> browse(context, target.v1)
                    is TextTarget.Note -> note = target
                    is TextTarget.Place -> {
                        val (entry, offset) = target.v1.entry to target.v1.offset.toInt()
                        val here = text.offset(entry, offset)
                        if (here != null) {
                            place.follow(here)
                        } else {
                            // From the flow of the book to a chapter outside it, or back.
                            val onward = LibraryModel.ask {
                                val found = it.entry(entry)
                                Opening.of(found, it.folder(found.folder), Opening.Place.Link(entry, offset))
                            }
                            place.save()
                            open(onward)
                        }
                    }
                    null -> {}
                }
            }
        }
    }
    Scaffold(
        topBar = {
            TopAppBar(
                title = { Text(chapter?.title ?: shown.title, maxLines = 1, overflow = TextOverflow.Ellipsis) },
                navigationIcon = { BackButton(close) },
                actions = {
                    if (isBook) IconButton({ showsChapters = true }) { Icon(painterResource(R.drawable.contents), "Chapters") }
                },
            )
        },
        floatingActionButton = {
            origin.value?.let { origin ->
                ExtendedFloatingActionButton({ move { place.go(origin, saves = true) } }) {
                    Icon(painterResource(R.drawable.undo), null)
                    Text("Back to where you were", Modifier.padding(start = 12.dp))
                }
            }
        },
        floatingActionButtonPosition = FabPosition.Center,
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
    ) { padding ->
        // The last lines can be scrolled out from under the button.
        TextList(text, list, selector, shown.images, padding, if (origin.value == null) 0.dp else 88.dp, ::follow)
    }
    note?.let { NoteSheet(it) { note = null } }
    if (showsChapters) ChaptersSheet(text.chapters, chapter, close = { showsChapters = false }) {
        showsChapters = false
        move { place.go(text.startOf(it), saves = false) }
    }
}

/** A book is someone else's: only what a browser or a mail program opens. */
private fun browse(context: Context, address: String) {
    val uri = address.toUri().normalizeScheme()
    if (uri.scheme !in listOf("http", "https", "mailto")) return
    val action = if (uri.scheme == "mailto") Intent.ACTION_SENDTO else Intent.ACTION_VIEW
    try {
        context.startActivity(Intent(action, uri))
    } catch (_: ActivityNotFoundException) {
        LibraryModel.problem = "No app here opens $address"
    }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
private fun NoteSheet(note: TextTarget.Note, close: () -> Unit) {
    ModalBottomSheet(close) {
        SelectionContainer {
            Column(Modifier.fillMaxWidth().verticalScroll(rememberScrollState()).padding(horizontal = 24.dp).padding(bottom = 24.dp)) {
                Text(note.label, Modifier.padding(bottom = 8.dp), style = MaterialTheme.typography.titleMedium)
                Text(note.text, style = MaterialTheme.typography.bodyLarge, fontFamily = FontFamily.Serif)
            }
        }
    }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
private fun ChaptersSheet(chapters: List<ReadingChapter>, current: ReadingChapter?, close: () -> Unit, choose: (ReadingChapter) -> Unit) {
    ModalBottomSheet(close) {
        // With some of those before it.
        LazyColumn(state = rememberLazyListState((chapters.indexOf(current) - 2).coerceAtLeast(0))) {
            items(chapters, key = { it.entry }) { chapter ->
                val isCurrent = chapter.entry == current?.entry
                ListItem(
                    headlineContent = { Text(chapter.title) },
                    trailingContent = if (isCurrent) ({ Icon(painterResource(R.drawable.check), "Current") }) else null,
                    colors = ListItemDefaults.colors(containerColor = Color.Transparent),
                    modifier = Modifier.clickable { choose(chapter) },
                )
            }
        }
    }
}

/** The links of a paragraph that has too many for the actions of a screen reader. */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
private fun LinksSheet(links: List<Pair<String, ReadingSpan>>, close: () -> Unit, choose: (ReadingSpan) -> Unit) {
    ModalBottomSheet(close) {
        LazyColumn {
            items(links) { (name, link) ->
                ListItem(
                    headlineContent = { Text(name) },
                    colors = ListItemDefaults.colors(containerColor = Color.Transparent),
                    modifier = Modifier.clickable { choose(link) },
                )
            }
        }
    }
}

private fun note(text: ReaderText, selection: TextRange): NewNote? {
    val (chapter, start) = text.place(selection.min) ?: return null
    if (selection.max > chapter.end.toInt()) return null
    val end = selection.max - chapter.start.toInt()
    return NewNote(chapter.entry, chapter.text ?: return null, start.toUInt(), end.toUInt(), "")
}

/** Where the reader is: the first line that is not above the top of the screen. */
class ReadingLine(private val text: ReaderText, private val list: LazyListState, private val selector: Selector) {
    /** The one found last: once the screen is gone, nothing says where its lines were. */
    private var last = 0

    fun current(): Int {
        if (!selector.isGone) last = find()
        return last
    }

    private fun find(): Int {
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
        if (line > 0) {
            list.scrollBy(origin.y + layout.getLineTop(line))
            // The coordinates of the block follow with the next layout, and the line is found by them.
            withFrameNanos { }
            withFrameNanos { }
        }
    }
}

/**
 * Where the user is in an open text. It is saved only once they read on, unless they chose the place. `left` is where this
 * reader is opened again, and `origin` where the user was before they followed a link.
 */
class ReadingPosition(
    private val text: ReaderText,
    private val line: ReadingLine,
    private val left: MutableState<Int?>,
    private val origin: MutableState<Int?>,
) {
    /** What was saved, or shown without being saved; none while a place is being shown. */
    private var known: Int? = null
    /** Saving failed, so it is tried again at the next occasion. */
    private var isOwed = false

    /** Saves the place if the user has read on. */
    fun save() {
        val now = line.current()
        if (known == null || known == now && !isOwed) return
        store(now)
    }

    private fun store(now: Int) {
        left.value = now
        val (chapter, inside) = text.place(now) ?: return
        val identity = chapter.text ?: return
        known = now
        isOwed = false
        LibraryModel.change(failed = { if (known == now) isOwed = true }) {
            it.saveReadingPlace(chapter.entry, inside.toUInt(), identity)
        }
    }

    suspend fun show(offset: Int) {
        known = null
        isOwed = false
        try {
            line.show(offset)
        } finally {
            // The user can take the text away before it is there.
            val now = line.current()
            known = now
            left.value = now
        }
    }

    /** Shows a place the user chose in this text. */
    suspend fun go(offset: Int, saves: Boolean) {
        save()
        show(offset)
        if (saves) store(line.current())
        // Only now: a finger can have ended it before.
        origin.value = null
    }

    /** Follows a link. It can be an accident, so there is a way back. */
    suspend fun follow(offset: Int) {
        save()
        val before = line.current()
        try {
            show(offset)
        } finally {
            origin.value = before
        }
    }
}

/** Shows the place at the start, and saves it when the user stopped scrolling. Opening alone saves nothing. */
@Composable
private fun KeepPlace(list: LazyListState, place: ReadingPosition, offset: Int) {
    LaunchedEffect(place) {
        // On its own: a finger that takes the text ends it.
        launch { place.show(offset) }.join()
        snapshotFlow { list.isScrollInProgress }.collectLatest { scrolls ->
            if (!scrolls) {
                delay(400)
                place.save()
            }
        }
    }
    LifecycleEventEffect(Lifecycle.Event.ON_PAUSE) { place.save() }
    DisposableEffect(place) { onDispose { place.save() } }
}

@Composable
private fun TextList(text: ReaderText, list: LazyListState, selector: Selector, images: Map<String, String>, padding: PaddingValues, below: Dp, follow: (ReadingSpan) -> Unit) {
    BoxWithConstraints(Modifier.padding(padding).fillMaxSize()) {
        val height = constraints.maxHeight
        LazyColumn(Modifier.fillMaxSize().selectable(text, selector, follow), list, PaddingValues(bottom = below)) {
            items(text.blocks.size, key = { it }, contentType = { text.blocks[it].kind::class }) { index ->
                Block(text, index, images, follow)
            }
        }
        Handles(text, list, selector)
        FastScroller(text, list, height)
    }
}

@Composable
private fun Block(text: ReaderText, index: Int, images: Map<String, String>, follow: (ReadingSpan) -> Unit) {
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
            // A screen reader has no finger to put on a link.
            val links = remember(block) { text.linkNames(index) }
            var showsLinks by remember { mutableStateOf(false) }
            // Android refuses 32 actions, and nobody wants to hear that many.
            val actions =
                if (links.size > 8) listOf(CustomAccessibilityAction("Show ${links.size} links") { showsLinks = true; true })
                else links.map { (name, link) -> CustomAccessibilityAction("Open $name") { follow(link); true } }
            if (showsLinks) LinksSheet(links, close = { showsLinks = false }) {
                showsLinks = false
                follow(it)
            }
            DisposableEffect(index) { onDispose { text.shown.remove(index) } }
            Row(inset.padding(top = if (level == null) 0.dp else 24.dp, bottom = if (text.isUnfinished(index)) 0.dp else 10.dp)) {
                if (block.marker is Marker.Bullet) Text("•", Modifier.width(16.dp).offset((-2).dp), color, fontSize = 18.sp)
                Text(
                    styled,
                    Modifier.onPlaced { text.shown[index]?.coordinates = it }.drawBehind { drawSelection(text, index, highlight) }
                        .semantics { if (actions.isNotEmpty()) customActions = actions },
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
