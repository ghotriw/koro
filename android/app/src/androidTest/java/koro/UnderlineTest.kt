package koro

import androidx.compose.ui.text.TextLayoutResult
import androidx.compose.ui.text.TextMeasurer
import androidx.compose.ui.text.TextRange
import androidx.compose.ui.text.font.createFontFamilyResolver
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.unit.sp
import androidx.compose.ui.unit.Constraints
import androidx.compose.ui.unit.Density
import androidx.compose.ui.unit.LayoutDirection
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import kotlin.math.ceil
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith

/** Where the lines under a note are, in texts as Android lays them out. */
@RunWith(AndroidJUnit4::class)
class UnderlineTest {
    private val measurer = TextMeasurer(
        createFontFamilyResolver(InstrumentationRegistry.getInstrumentation().targetContext), Density(2f), LayoutDirection.Ltr,
    )

    private fun layout(text: String, width: Int = 2000) = measurer.measure(text, constraints = Constraints(maxWidth = width))

    /** Whether exactly the characters of the range have a line under their middle. */
    private fun check(layout: TextLayoutResult, range: TextRange) {
        val lines = underlines(layout, range)
        val text = layout.layoutInput.text.text
        for (offset in text.indices) {
            val box = layout.getBoundingBox(offset)
            if (box.width <= 0f || text[offset] == ' ') continue
            val isUnder = lines.any { box.center.x in it.left..it.right && it.top in box.top..box.bottom }
            assertEquals("'${text[offset]}' at $offset, $lines", offset in range.min..<range.max, isUnder)
        }
    }

    @Test fun aLineBrokenAtADashIsNotUnderlinedWhole() {
        val text = "he said well\u2014known words"
        val width = ceil(layout("he said well\u2014").size.width.toFloat()).toInt() + 1
        val layout = layout(text, width)
        assertEquals(text.indexOf("known"), layout.getLineStart(1))
        check(layout, TextRange(text.indexOf("well"), text.indexOf(" words")))
    }

    @Test fun aLineOfBothDirectionsHasOnlyTheWordsOfTheNote() {
        // Three words in Hebrew, from the right to the left.
        val text = "word \u05e9\u05dc\u05d5\u05dd \u05e2\u05d5\u05dc\u05dd \u05d8\u05d5\u05d1 end"
        val layout = layout(text)
        assertEquals(1, layout.lineCount)
        check(layout, TextRange(0, 9))
        assertEquals(2, underlines(layout, TextRange(0, 9)).size)
    }

    @Test fun aWrappedWordKeepsItsHeightWithMoreLineSpacing() {
        val word = "extraordinary"
        fun boxes(spacing: Int): List<androidx.compose.ui.geometry.Rect> {
            val layout = measurer.measure(word, style = TextStyle(fontSize = 16.sp, lineHeight = spacing.sp),
                constraints = Constraints(maxWidth = 120))
            val boxes = spokenBoxes(layout, TextRange(0, word.length), 32f)
            assertTrue(layout.lineCount > 1)
            assertEquals(layout.lineCount, boxes.size)
            boxes.forEachIndexed { line, box ->
                assertEquals(layout.getLineLeft(line) - 3.2f, box.left, 0.01f)
                assertEquals(layout.getLineRight(line) + 3.2f, box.right, 0.01f)
                assertTrue(layout.getLineBaseline(line) in box.top..box.bottom)
            }
            return boxes
        }
        val normal = boxes(22)
        boxes(36).forEachIndexed { i, box -> assertEquals(normal[i].height, box.height, 0.01f) }
    }

    @Test fun aPlainPhraseHasOneLineInEachRow() {
        val text = "Some words that go over a few rows of a narrow column of text"
        val layout = layout(text, 300)
        assertTrue(layout.lineCount > 2)
        assertEquals(layout.lineCount, underlines(layout, TextRange(0, text.length)).size)
        check(layout, TextRange(5, text.length - 5))
    }
}
