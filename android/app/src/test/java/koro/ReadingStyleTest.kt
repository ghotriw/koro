package koro

import androidx.compose.ui.graphics.Color
import androidx.compose.ui.text.AnnotatedString
import androidx.compose.ui.unit.dp
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

class ReadingStyleTest {
    @Test fun savedStyleKeepsBothPalettesAndReadsOldPreferences() {
        val old = ReaderStyle.from(mapOf("font" to "Sans", "size" to 23, "spacing" to 165))
        assertEquals(ReaderStyle(Typeface.Sans, 23, 165), old)
        val style = old.copy(weight = Weight.Light, characters = -4, words = 8, margins = 4,
            light = ReaderColors(40, 100, -60), dark = ReaderColors(100, 0, 80))
        assertEquals(style, ReaderStyle.from(style.values()))
        assertEquals(ReaderStyle(light = style.light, dark = style.dark), style.resetTypography())
        assertEquals(style.copy(dark = ReaderColors.Dark), style.withColors(true, ReaderColors.Dark))
    }

    @Test fun opaqueColorsFollowThePage() {
        val night = ReaderColors(100, 0, 100).palette(true)
        assertEquals(Color.Black, night.page)
        assertEquals(Color.White, night.ink)
        val day = ReaderColors(100, 100, 0).palette(false)
        assertEquals(Color.White, day.page)
        assertEquals(Color.Black, day.ink)
        val warm = ReaderColors(20, 60, 100).palette(false)
        assertTrue(warm.page.red > warm.page.blue)
        assertTrue(warm.ink.red > warm.ink.blue)
        assertEquals(1f, warm.ink.alpha)
    }

    @Test fun spacingKeepsOffsetsAndMarginsUseTheViewport() {
        val style = ReaderStyle(words = 12, margins = -10)
        val source = AnnotatedString("😀 a\u00a0b")
        val spaced = style.spaced(source)
        assertEquals(source.text, spaced.text)
        assertEquals(listOf(2, 4), spaced.spanStyles.map { it.start })
        assertEquals(0.dp, style.margin(400.dp))
        assertEquals(60.dp, style.copy(margins = 10).margin(400.dp))
    }
}
