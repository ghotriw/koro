package koro

import android.content.ActivityNotFoundException
import android.content.Context
import android.content.Intent
import androidx.compose.animation.core.EaseInOut
import androidx.compose.animation.core.tween
import androidx.compose.foundation.Canvas
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.gestures.animateScrollBy
import androidx.compose.foundation.gestures.awaitEachGesture
import androidx.compose.foundation.gestures.awaitFirstDown
import androidx.compose.foundation.gestures.detectVerticalDragGestures
import androidx.compose.foundation.gestures.scrollBy
import androidx.compose.foundation.layout.Arrangement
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
import androidx.compose.material3.Button
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.ExtendedFloatingActionButton
import androidx.compose.material3.FabPosition
import androidx.compose.material3.FloatingActionButton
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
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.produceState
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.runtime.snapshotFlow
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.drawBehind
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.ImageBitmap
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.input.pointer.PointerEventPass
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.layout.layout
import androidx.compose.ui.layout.onPlaced
import androidx.compose.ui.layout.onSizeChanged
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalWindowInfo
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.semantics.CustomAccessibilityAction
import androidx.compose.ui.semantics.customActions
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.IntOffset
import androidx.compose.ui.unit.IntSize
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.core.net.toUri
import kotlin.math.abs
import kotlin.math.roundToInt
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.async
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.collectLatest
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import uniffi.koro.Marker
import uniffi.koro.ReadingBlockKind
import uniffi.koro.ReadingChapter
import uniffi.koro.ReadingSpan
import uniffi.koro.TextTarget

@Composable
fun ReaderScreen(opening: Opening, playback: ReaderPlayback, open: (Opening) -> Unit, close: () -> Unit) {
    val left = rememberSaveable { mutableStateOf<Int?>(null) }
    val origin = rememberSaveable { mutableStateOf<Int?>(null) }
    val returnTarget = rememberSaveable { mutableStateOf<Int?>(null) }
    val was = rememberSaveable { mutableStateOf<Known?>(null) }
    var opened by remember { mutableStateOf<Opened?>(null) }
    var attempts by remember { mutableIntStateOf(0) }
    val library = LocalLibrary.current
    LaunchedEffect(opening, attempts) {
        opened = null
        val fonts = async(Dispatchers.IO) { ReaderFont.available }
        val result = library.open(opening, left.value)
        fonts.await()
        opened = result
        if (opened == Opened.Gone) close()
    }
    (opened as? Opened.Failed)?.let {
        CannotOpen(it.reason, close) { attempts += 1 }
        return
    }
    val shown = (opened as? Opened.Shown)?.text
    if (shown == null || shown.text.blocks.isEmpty()) {
        Box(Modifier.fillMaxSize(), Alignment.Center) {
            if (shown == null) CircularProgressIndicator(color = koroAccent) else Text("There is no text here")
        }
        return
    }
    Reader(shown, opening, playback, left, origin, returnTarget, was, open, close)
}

/** The text could not be read. It is not gone, so the user stays and can try again. */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
private fun CannotOpen(reason: String, close: () -> Unit, retry: () -> Unit) {
    Scaffold(topBar = { TopAppBar(title = {}, navigationIcon = { BackButton(close) }) }) { padding ->
        // The reason can be long and the screen small.
        val modifier = Modifier.padding(padding).fillMaxSize().verticalScroll(rememberScrollState()).padding(32.dp)
        Column(modifier, Arrangement.Center, Alignment.CenterHorizontally) {
            Text("This cannot be opened", style = MaterialTheme.typography.titleLarge)
            Text(reason, Modifier.padding(vertical = 16.dp))
            Button(retry, colors = koroButtonColors()) { Text("Try again") }
        }
    }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
private fun Reader(
    shown: OpenedText,
    opening: Opening,
    playback: ReaderPlayback,
    left: MutableState<Int?>,
    origin: MutableState<Int?>,
    returnTarget: MutableState<Int?>,
    was: MutableState<Known?>,
    open: (Opening) -> Unit,
    close: () -> Unit,
) {
    val text = shown.text
    // A third of what the bars leave free on a phone. Not of the list: that is smaller once the player bar is there, and the
    // line need not move by that.
    val window = LocalWindowInfo.current
    val height = { window.containerSize.height * 2 / 9 }
    val list = rememberLazyListState(text.firstBlockAt(shown.offset), -height())
    val selector = remember(text) { Selector(text, list) }
    val line = remember(text) { ListReadingLine(text, list, selector, height) }
    val library = LocalLibrary.current
    val scope = rememberCoroutineScope()
    val context = LocalContext.current
    val model = remember(text) {
        ReaderModel(library, scope, text, line, playback, opening.id.takeIf { opening.isBook }, left, origin, returnTarget, was, open) { address ->
            if (!browse(context, address)) library.problem = "No app here opens $address"
        }
    }
    KeepPlace(list, line, model, shown, opening.place)
    LaunchedEffect(text, library.noteRevision) {
        library.attempt {
            text.noted = text.places(library.ask { loadNotes(it, opening.id, opening.isBook) }.flatMap { it.notes })
        }
    }

    val chapter by remember(text) { derivedStateOf { text.chapterAt(model.place) } }
    val copy = rememberCopy()
    val prefs = remember { context.getSharedPreferences("reader", 0) }
    var style by remember {
        mutableStateOf(ReaderStyle.from(prefs.all))
    }
    var reflow by remember(model) { mutableStateOf<Reflow?>(null) }
    LaunchedEffect(reflow) {
        val change = reflow ?: return@LaunchedEffect
        change.placed.await()
        if (reflow === change) {
            model.afterStyleChange()
            reflow = null
        }
    }
    var showsChapters by remember { mutableStateOf(false) }
    var showsNotes by rememberSaveable { mutableStateOf(false) }
    var showsAudio by rememberSaveable { mutableStateOf(false) }
    Scaffold(
        topBar = {
            TopAppBar(
                title = { Text(chapter?.title ?: shown.title, maxLines = 1, overflow = TextOverflow.Ellipsis) },
                navigationIcon = { BackButton(close) },
                actions = {
                    // The chapters of a whole book have theirs on its own screen.
                    if (!opening.isBook) IconButton({ showsAudio = true }) { Icon(painterResource(R.drawable.audio), "Audio") }
                    IconButton({ showsNotes = true }) { Icon(painterResource(R.drawable.note), "Notes") }
                    ReaderMenu(style, text.text, { model.place }, chapters = if (opening.isBook) ({ showsChapters = true }) else null) {
                        if (style == it) return@ReaderMenu
                        if (style.copy(light = it.light, dark = it.dark) != it) {
                            if (reflow == null) model.beforeStyleChange()
                            reflow = Reflow()
                        }
                        style = it
                        it.save(prefs)
                    }
                },
            )
        },
        floatingActionButton = {
            Column(Modifier, Arrangement.spacedBy(12.dp), Alignment.CenterHorizontally) {
                // Above the bar and not in it, or the text would move at every tapped word.
                PreparingSpeech(playback.status?.controlsSound == true && LocalLibrary.current.player.held.preparesSpeech)
                if (model.showsReturn) {
                    Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                        ExtendedFloatingActionButton(model::goBack, Modifier.weight(1f, fill = false)) {
                            Icon(painterResource(R.drawable.undo), null)
                            Text("Back to where you were", Modifier.padding(start = 12.dp))
                        }
                        FloatingActionButton(model::dismissReturn) {
                            Icon(painterResource(R.drawable.close), "Dismiss")
                        }
                    }
                }
            }
        },
        floatingActionButtonPosition = FabPosition.Center,
        bottomBar = {
            val selection = text.selection
            if (selection != null) BottomAppBar {
                TextButton({
                    copy(text.text.substring(selection.min, selection.max))
                    text.selection = null
                }) { Text("Copy") }
                // A note belongs to one chapter.
                model.newNote(selection)?.let { new ->
                    TextButton({
                        model.add(new)
                        text.selection = null
                    }) { Text("Save as a note") }
                }
                TextButton({ text.selection = null }) { Text("Cancel") }
            } else if (playback.status != null) {
                Column {
                    if (playback.status?.controlsSound == true) PlayerBanner(LocalLibrary.current.player.held)
                    PlayerBar(playback, model.playedChapter, playback::press)
                }
            }
        },
    ) { padding ->
        // The last lines can be scrolled out from under the button.
        androidx.compose.runtime.CompositionLocalProvider(LocalStyle provides style) {
            // Keep the space after dismissal so the list cannot scroll back at the end.
            TextList(text, list, selector, shown.images, padding, if (origin.value == null) 0.dp else 88.dp, model, reflow)
        }
    }
    AsksToLeaveChapter(playback)
    model.note?.let { NoteSheet(it) { model.note = null } }
    if (showsChapters) ChaptersSheet(text.chapters, chapter, close = { showsChapters = false }) {
        showsChapters = false
        model.goTo(it)
    }
    // Those of the whole book, also in a chapter that is read on its own.
    if (showsAudio) EntryAudioSheet(opening.id) { showsAudio = false }
    if (showsNotes) NotesSheet(shown.book ?: opening.id, shown.book != null, chapter?.entry, close = { showsNotes = false }) {
        showsNotes = false
        // An entry whose note is no longer in it stays where it is.
        if (shown.book != null || it.range != null) model.goTo(it)
    }
}

/** Says whether an app opened the address. A book is someone else's: only what a browser or a mail program opens. */
private fun browse(context: Context, address: String): Boolean {
    val uri = address.toUri().normalizeScheme()
    val action = if (uri.scheme == "mailto") Intent.ACTION_SENDTO else Intent.ACTION_VIEW
    try {
        context.startActivity(Intent(action, uri))
        return true
    } catch (_: ActivityNotFoundException) {
        return false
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

/** The line at a height of a list, in pixels from its top: at `share`, but in a short window not below the middle. All it needs is in the last measuring of the list, which is there at once after a scroll. */
class ListReadingLine(
    private val text: ReaderText, private val list: LazyListState, private val selector: Selector, private val share: () -> Int,
) : ReadingLine {
    var height = share()
    val pictureChanges get() = text.pictureChanges

    /** What the lines and the place of this one depend on: how wide the text is, and the height this should have. */
    fun size(): IntSize {
        val free = list.layoutInfo.viewportSize
        // Before the first layout there is none.
        return IntSize(free.width, if (free.height > 0) minOf(share(), free.height / 2) else share())
    }

    /** The one found last: once the screen is gone, nothing says where its lines were. */
    private var last = 0

    override fun current(): Int {
        if (!selector.isGone) last = find()
        return last
    }

    private fun find(): Int {
        // One that ends there by a pixel or two is read.
        val at = height + 2
        val items = list.layoutInfo.visibleItemsInfo
        // The end of a short text can be above it.
        val item = items.firstOrNull { it.offset + it.size > at } ?: items.lastOrNull() ?: return 0
        val start = text.blocks[item.index].start.toInt()
        val shown = text.shown[item.index] ?: return start
        val inside = (at - item.offset - shown.top).toFloat()
        return if (inside <= 0) start else start + shown.layout.run { getLineStart(getLineForVerticalPosition(inside)) }
    }

    override suspend fun show(offset: Int) {
        val index = text.firstBlockAt(offset)
        // Both measure the list before they return.
        list.scrollToItem(index, -height)
        val item = list.layoutInfo.visibleItemsInfo.find { it.index == index } ?: return
        val shown = text.shown[index] ?: return
        val inside = (offset - text.blocks[index].start.toInt()).coerceIn(0, shown.layout.layoutInput.text.length)
        val line = shown.layout.getLineForOffset(inside)
        // The start of a block shows it with the space above it.
        if (line > 0) list.scrollBy(item.offset + shown.top + shown.layout.getLineTop(line) - height)
    }

    override suspend fun reveal(offset: Int) {
        val index = text.blockAt(offset).coerceAtLeast(0)
        val item = list.layoutInfo.visibleItemsInfo.find { it.index == index }
        val layout = text.shown[index]?.layout
        if (item == null || layout == null) return show(offset)
        val line = layout.getLineForOffset((offset - text.blocks[index].start.toInt()).coerceIn(0, layout.layoutInput.text.length))
        val way = item.offset - height + if (line > 0) text.shown.getValue(index).top + layout.getLineTop(line) else 0f
        // At the start and the end of a text there is nothing to scroll.
        val canMove = if (way < 0) list.canScrollBackward else list.canScrollForward
        if (abs(way) > 2 && canMove) {
            list.animateScrollBy(way, tween(durationMillis = 350, easing = EaseInOut))
        }
    }
}

/** Shows the place at the start, and tells it when the user stopped scrolling. Opening alone is no reading, and another size is
 * none either. */
@Composable
private fun KeepPlace(list: LazyListState, line: ListReadingLine, model: ReaderModel, shown: OpenedText, place: Opening.Place) {
    LaunchedEffect(model) {
        var size = line.size()
        var pictures = 0
        // Where the user was in the last text of this size: in the next one other words are at the line.
        var seen = model.place
        snapshotFlow { Triple(line.size(), line.pictureChanges, model.place) }.collect { (now, changes, place) ->
            // While the user scrolls, a picture that comes in must not stop them.
            val isMoved = now != size || changes != pictures && !list.isScrollInProgress
            pictures = changes
            if (!isMoved) {
                seen = place
            } else {
                size = now
                line.height = now.height
                model.resized(seen)
            }
        }
    }
    LaunchedEffect(model) {
        snapshotFlow { list.isScrollInProgress }.collectLatest { scrolls ->
            if (scrolls) {
                model.scrolled()
            } else {
                delay(400)
                model.tellPlace()
            }
        }
    }
    DisposableEffect(model) {
        model.begin(shown, place)
        onDispose(model::end)
    }
}

private class Reflow {
    val placed = kotlinx.coroutines.CompletableDeferred<Unit>()
}

@Composable
private fun TextList(
    text: ReaderText,
    list: LazyListState,
    selector: Selector,
    images: Map<String, String>,
    padding: PaddingValues,
    below: Dp,
    model: ReaderModel,
    reflow: Reflow?,
) {
    // Also a finger that moves nothing, or holds the thumb at the edge.
    val held = Modifier.pointerInput(model) {
        awaitEachGesture {
            awaitFirstDown(requireUnconsumed = false, PointerEventPass.Initial)
            model.held(true)
            try {
                while (awaitPointerEvent(PointerEventPass.Initial).changes.any { it.pressed }) continue
            } finally {
                model.held(false)
            }
        }
    }
    val style = LocalStyle.current
    val paint = style.colors(LocalDark.current).palette(LocalDark.current)
    BoxWithConstraints(Modifier.padding(padding).fillMaxSize().background(paint.page).then(held)) {
        val margin = style.margin(maxWidth)
        val height = constraints.maxHeight
        // The viewport can stay the same size even when every line has changed.
        val measured = Modifier.fillMaxSize().layout { child, bounds ->
            val page = child.measure(bounds)
            layout(page.width, page.height) {
                page.place(0, 0)
                reflow?.placed?.complete(Unit)
            }
        }
        LazyColumn(measured.selectable(text, selector, model), list, PaddingValues(bottom = below)) {
            items(text.blocks.size, key = { it }, contentType = { text.blocks[it].kind::class }) { index ->
                Block(text, index, images, margin, paint, model::follow)
            }
        }
        Handles(text, list, selector)
        FastScroller(text, list, height)
    }
}

@Composable
private fun Block(
    text: ReaderText, index: Int, images: Map<String, String>, margin: Dp, paint: ReaderPalette, follow: (ReadingSpan) -> Unit,
) {
    val block = text.blocks[index]
    val indent = (block.quotes.toInt() + block.lists.toInt()) * 20
    val inset = Modifier.fillMaxWidth().padding(start = margin + indent.dp, end = margin)
    val quiet = paint.ink
    when (val kind = block.kind) {
        is ReadingBlockKind.Image -> {
            var height by remember { mutableIntStateOf(0) }
            Picture(images[kind.resource], kind.description, inset.onSizeChanged {
                if (height != 0 && it.height != height) text.pictureChanges += 1
                height = it.height
            })
        }
        is ReadingBlockKind.SceneBreak -> Text("* * *", inset.padding(vertical = 16.dp), quiet, textAlign = TextAlign.Center)
        is ReadingBlockKind.Unreadable -> Text("This chapter cannot be opened", inset.padding(vertical = 16.dp), quiet)
        else -> {
            val style = LocalStyle.current
            val styled = remember(text, index, paint.link, style.size, style.characters, style.words) {
                style.spaced(text.styled(index, paint.link))
            }
            val level = (kind as? ReadingBlockKind.Heading)?.level?.toInt()
            val color = paint.ink
            val spoken = paint.spoken
            val highlight = koroAccent.copy(alpha = 0.3f)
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
            val space = if (level == null) 0.dp else 24.dp
            val top = with(LocalDensity.current) { space.roundToPx() }
            Row(inset.padding(top = space, bottom = if (text.isUnfinished(index)) 0.dp else 10.dp)) {
                if (block.marker is Marker.Bullet) Text("•", Modifier.width(16.dp).offset((-2).dp), color, fontSize = 18.sp)
                Text(
                    styled,
                    Modifier.onPlaced { text.shown[index]?.coordinates = it }.drawBehind {
                        drawSpokenWord(text, index, spoken)
                        drawRange(text.selection, text, index, highlight)
                        drawNotes(text, index)
                    }
                        .semantics { if (actions.isNotEmpty()) customActions = actions },
                    color,
                    style = style.textStyle(level),
                    onTextLayout = { layout ->
                        // The same block laid out again stays where it is.
                        text.shown[index] = ShownBlock(layout, top).also { it.coordinates = text.shown[index]?.coordinates }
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
    val color = koroAccent.copy(alpha = 0.5f)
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

@Composable
internal fun ReaderMenu(
    style: ReaderStyle,
    text: String,
    place: () -> Int,
    chapters: (() -> Unit)?,
    set: (ReaderStyle) -> Unit,
) {
    var expanded by remember { mutableStateOf(false) }
    var showsStyle by rememberSaveable { mutableStateOf(false) }
    Box {
        IconButton({ expanded = true }) { Icon(painterResource(R.drawable.more), "Reader options") }
        DropdownMenu(expanded, { expanded = false }) {
            if (chapters != null) DropdownMenuItem(
                text = { Text("Contents") },
                leadingIcon = { Icon(painterResource(R.drawable.contents), null) },
                onClick = {
                    expanded = false
                    chapters()
                },
            )
            DropdownMenuItem(
                text = { Text("Reading style") },
                leadingIcon = { Text("Aa") },
                onClick = {
                    expanded = false
                    showsStyle = true
                },
            )
        }
    }
    if (showsStyle) StylePicker(style, text, place) {
        showsStyle = false
        set(it)
    }
}
