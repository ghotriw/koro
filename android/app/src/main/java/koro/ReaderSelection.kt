package koro

import android.graphics.Paint
import androidx.compose.foundation.Canvas
import androidx.compose.foundation.gestures.awaitEachGesture
import androidx.compose.foundation.gestures.awaitFirstDown
import androidx.compose.foundation.gestures.awaitLongPressOrCancellation
import androidx.compose.foundation.gestures.detectDragGestures
import androidx.compose.foundation.gestures.detectTapGestures
import androidx.compose.foundation.gestures.scrollBy
import androidx.compose.foundation.layout.offset
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.lazy.LazyListState
import androidx.compose.material3.MaterialTheme
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.compose.runtime.withFrameNanos
import androidx.compose.ui.Modifier
import androidx.compose.ui.geometry.CornerRadius
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Rect
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.drawscope.DrawScope
import androidx.compose.ui.hapticfeedback.HapticFeedbackType
import androidx.compose.ui.input.pointer.PointerEventPass
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.input.pointer.positionChange
import androidx.compose.ui.layout.LayoutCoordinates
import androidx.compose.ui.layout.onPlaced
import androidx.compose.ui.platform.LocalHapticFeedback
import androidx.compose.ui.text.TextLayoutResult
import androidx.compose.ui.text.TextRange
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.IntOffset
import androidx.compose.ui.unit.dp
import kotlin.math.roundToInt
import uniffi.koro.ReadingSpan

/**
 * Selection across the blocks of a list. Compose's own keeps only what is on the screen, and a selection here can begin
 * chapters away. It is a range of the whole text; each block draws its part.
 */
class Selector(private val text: ReaderText, private val list: LazyListState) {
    private var area: LayoutCoordinates? = null

    /** The finger, in the list; none when nothing is dragged. */
    var finger by mutableStateOf<Offset?>(null)
        private set
    /** What stays selected while the finger moves: the word it began on, or the other end. */
    private var fixed = TextRange.Zero
    private var byWords = false

    /** Whether the list was on the screen and has left it. */
    val isGone: Boolean get() = area?.isAttached == false

    fun placed(coordinates: LayoutCoordinates) { area = coordinates }

    fun begin(at: Offset): Boolean {
        val offset = offsetAt(at) ?: return false
        fixed = text.wordAt(offset)
        if (fixed.collapsed) return false
        byWords = true
        finger = at
        text.selection = fixed
        return true
    }

    /** Takes one end by its handle. */
    fun beginHandle(isStart: Boolean, at: Offset) {
        val selection = text.selection ?: return
        fixed = TextRange(if (isStart) selection.max else selection.min)
        byWords = false
        finger = at
    }

    fun move(by: Offset) {
        finger = finger?.plus(by)
        extend()
    }

    fun end() { finger = null }

    fun extend() {
        val offset = finger?.let(::offsetAt) ?: return
        val reached = if (byWords) text.wordAt(offset) else TextRange(offset)
        val range = TextRange(minOf(fixed.min, reached.min), maxOf(fixed.max, reached.max))
        if (!range.collapsed) text.selection = range
    }

    /** How far to scroll in a frame while the finger is near an edge. */
    fun scrollStep(): Float {
        val y = finger?.y ?: return 0f
        val height = list.layoutInfo.viewportSize.height
        val edge = height / 8f
        return when {
            y < edge -> (y - edge) / 8
            y > height - edge -> (y - height + edge) / 8
            else -> 0f
        }
    }

    /** The offset in the text under a point of the list. */
    private fun offsetAt(point: Offset): Int? {
        val items = list.layoutInfo.visibleItemsInfo
        val item = items.lastOrNull { it.offset <= point.y } ?: items.firstOrNull() ?: return null
        val block = text.blocks[item.index]
        val shown = text.shown[item.index] ?: return block.start.toInt()
        val origin = originOf(item.index) ?: return null
        return block.start.toInt() + shown.layout.getOffsetForPosition(point - origin)
    }

    /** The character under a finger; none beside the text. */
    fun characterAt(point: Offset): Int? {
        val item = list.layoutInfo.visibleItemsInfo.lastOrNull { it.offset <= point.y } ?: return null
        val layout = text.shown[item.index]?.layout ?: return null
        val at = point - (originOf(item.index) ?: return null)
        val line = layout.getLineForVerticalPosition(at.y)
        if (at.y < layout.getLineTop(line) || at.y > layout.getLineBottom(line)) return null
        // The place between two characters that is nearest.
        val near = layout.getOffsetForPosition(at)
        val found = listOf(near, near - 1).find {
            it in 0..<layout.layoutInput.text.length && layout.getBoundingBox(it).run { at.x in left..right && layout.getLineForOffset(it) == line }
        } ?: return null
        return text.blocks[item.index].start.toInt() + found
    }

    /** The link or the note reference under a finger, or beside it by no more than `slop`: the number of a note is narrower
     * than a finger. */
    fun linkAt(point: Offset, slop: Float): ReadingSpan? {
        val item = list.layoutInfo.visibleItemsInfo.lastOrNull { it.offset <= point.y } ?: return null
        val layout = text.shown[item.index]?.layout ?: return null
        val at = point - (originOf(item.index) ?: return null)
        val line = layout.getLineForVerticalPosition(at.y)
        // The nearest line can be far above, at the end of a short text.
        if (at.y < layout.getLineTop(line) - slop || at.y > layout.getLineBottom(line) + slop) return null
        val start = text.blocks[item.index].start.toInt()
        val (lineStart, lineEnd) = layout.getLineStart(line) to layout.getLineEnd(line, visibleEnd = true)
        fun distance(span: ReadingSpan): Float {
            val from = maxOf(span.start.toInt() - start, lineStart)
            val to = minOf(span.end.toInt() - start, lineEnd)
            if (from >= to) return Float.MAX_VALUE
            val (first, last) = layout.getBoundingBox(from) to layout.getBoundingBox(to - 1)
            return maxOf(minOf(first.left, last.left) - at.x, at.x - maxOf(first.right, last.right), 0f)
        }
        return text.links(item.index).minByOrNull(::distance)?.takeIf { distance(it) <= slop }
    }

    /** Where the text of a block begins in the list. */
    fun originOf(index: Int): Offset? {
        val area = area?.takeIf { it.isAttached } ?: return null
        val own = text.shown[index]?.coordinates?.takeIf { it.isAttached } ?: return null
        return area.localPositionOf(own, Offset.Zero)
    }

    /** The bottom of the line at the start or the end of the selection; none when it is not on the screen. */
    fun handleAt(offset: Int, isStart: Boolean): Offset? {
        // Read so that a scroll moves the handle.
        val items = list.layoutInfo.visibleItemsInfo
        val index = text.blockAt(if (isStart) offset else offset - 1)
        if (items.none { it.index == index }) return null
        val layout = text.shown[index]?.layout ?: return null
        val origin = originOf(index) ?: return null
        val inside = (offset - text.blocks[index].start.toInt()).coerceIn(0, layout.layoutInput.text.length)
        val cursor = layout.getCursorRect(inside)
        return origin + Offset(cursor.left, cursor.bottom)
    }
}

@Composable
fun Modifier.selectable(text: ReaderText, selector: Selector, model: ReaderModel): Modifier {
    val haptics = LocalHapticFeedback.current
    return onPlaced(selector::placed)
        .pointerInput(text) {
            detectTapGestures {
                val link = if (text.selection == null) selector.linkAt(it, 16.dp.toPx()) else null
                when {
                    text.selection != null -> text.selection = null
                    link != null -> model.follow(link)
                    else -> selector.characterAt(it)?.let(model::tap)
                }
            }
        }
        .pointerInput(text) {
            awaitEachGesture {
                val down = awaitFirstDown(requireUnconsumed = false)
                val press = awaitLongPressOrCancellation(down.id) ?: return@awaitEachGesture
                if (!selector.begin(press.position)) return@awaitEachGesture
                haptics.performHapticFeedback(HapticFeedbackType.LongPress)
                try {
                    do {
                        // Before the list gets it, which would scroll.
                        val change = awaitPointerEvent(PointerEventPass.Initial).changes.find { it.id == press.id }
                        if (change != null) {
                            if (change.pressed) selector.move(change.positionChange())
                            change.consume()
                        }
                    } while (change?.pressed == true)
                } finally {
                    selector.end()
                }
            }
        }
}

/** The handles of the selection, and the scrolling while one is dragged to an edge. */
@Composable
fun Handles(text: ReaderText, list: LazyListState, selector: Selector) {
    LaunchedEffect(selector.finger != null) {
        while (selector.finger != null) {
            withFrameNanos { }
            val step = selector.scrollStep()
            if (step != 0f) {
                list.scrollBy(step)
                selector.extend()
            }
        }
    }
    if (text.selection == null) return
    for (isStart in listOf(true, false)) Handle(text, selector, isStart)
}

@Composable
private fun Handle(text: ReaderText, selector: Selector, isStart: Boolean) {
    val color = MaterialTheme.colorScheme.primary
    fun place() = text.selection?.let { selector.handleAt(if (isStart) it.min else it.max, isStart) }
    Canvas(
        Modifier
            .offset {
                // Out of sight when its line is.
                val at = place() ?: Offset(-1000f, -1000f)
                IntOffset(at.x.roundToInt() - (SIZE / 2).roundToPx(), at.y.roundToInt())
            }
            .size(SIZE)
            .pointerInput(text) {
                detectDragGestures(
                    // The finger is below the line it moves.
                    onDragStart = { place()?.let { at -> selector.beginHandle(isStart, at - Offset(0f, 8.dp.toPx())) } },
                    onDragEnd = selector::end,
                    onDragCancel = selector::end,
                ) { change, amount ->
                    change.consume()
                    selector.move(amount)
                }
            }
    ) { drawCircle(color, 9.dp.toPx(), Offset(size.width / 2, 9.dp.toPx())) }
}

private val SIZE = 40.dp

/** The part of a range that is in the block. */
fun DrawScope.drawRange(range: TextRange?, text: ReaderText, index: Int, color: Color) {
    val layout = text.shown[index]?.layout ?: return
    val part = range?.let { part(it, text, index, layout) } ?: return
    drawPath(layout.getPathForRange(part.min, part.max), color)
}

private val underline = Color(0xFFFFCC00)
private val spokenColor = underline.copy(alpha = 0.4f)

fun DrawScope.drawSpokenWord(text: ReaderText, index: Int) {
    val range = text.spoken ?: return
    val layout = text.shown[index]?.layout ?: return
    val local = part(range, text, index, layout) ?: return
    val em = layout.layoutInput.style.fontSize.toPx()
    val radius = CornerRadius(em * 0.16f)
    for (box in spokenBoxes(layout, local, em)) {
        drawRoundRect(spokenColor, box.topLeft, box.size, radius)
    }
}

/** Match the Apple reader's padding relative to the baseline, independent of line spacing. */
fun spokenBoxes(layout: TextLayoutResult, range: TextRange, em: Float): List<Rect> {
    val input = layout.layoutInput
    val paint = Paint().apply {
        typeface = input.fontFamilyResolver.resolve(
            input.style.fontFamily, input.style.fontWeight ?: FontWeight.Normal,
        ).value as android.graphics.Typeface
        textSize = em
    }
    val bounds = android.graphics.Rect()
    paint.getTextBounds("H", 0, 1, bounds)
    val above = -bounds.top + em * 0.13f
    val below = maxOf(paint.descent(), em * 0.2f) + em * 0.04f
    val pad = em * 0.1f
    return underlines(layout, range).map { Rect(it.left - pad, it.top - above, it.right + pad, it.top + below) }
}

/** A line under the words of each note. */
fun DrawScope.drawNotes(text: ReaderText, index: Int) {
    val layout = text.shown[index]?.layout ?: return
    val height = 2.dp.toPx()
    for (note in text.noted) {
        val part = part(note, text, index, layout) ?: continue
        for (line in underlines(layout, part)) drawRect(underline, line.topLeft.copy(y = line.top + 1.5f * height), Size(line.width, height))
    }
}

/** What to underline of a range: a rectangle without a height at each line it is in, and more where the line changes its
 * direction. By the characters, as the path of a selection goes on to the edge of a line that is broken inside a word. */
fun underlines(layout: TextLayoutResult, range: TextRange): List<Rect> {
    val boxes = FloatArray(4 * range.length)
    layout.multiParagraph.fillBoundingBoxes(range, boxes, 0)
    val found = ArrayList<Rect>()
    for (line in layout.getLineForOffset(range.min)..layout.getLineForOffset(range.max - 1)) {
        val y = layout.getLineBaseline(line)
        var words: Rect? = null
        // Without the space the line was broken at.
        for (offset in maxOf(range.min, layout.getLineStart(line))..<minOf(range.max, layout.getLineEnd(line, visibleEnd = true))) {
            val left = boxes[4 * (offset - range.min)]
            val right = boxes[4 * (offset - range.min) + 2]
            // A part of the letter before it.
            if (right <= left) continue
            val before = words
            if (before != null && left <= before.right + 1 && right >= before.left - 1) {
                words = Rect(minOf(left, before.left), y, maxOf(right, before.right), y)
            } else {
                before?.let(found::add)
                words = Rect(left, y, right, y)
            }
        }
        words?.let(found::add)
    }
    return found
}

/** The part of a range that is in a block, in the text of the block. */
private fun part(range: TextRange, text: ReaderText, index: Int, layout: TextLayoutResult): TextRange? {
    val block = text.blocks[index]
    val from = block.start.toInt()
    val start = maxOf(range.min, from) - from
    val end = minOf(range.max, block.end.toInt(), from + layout.layoutInput.text.length) - from
    return if (start < end) TextRange(start, end) else null
}
