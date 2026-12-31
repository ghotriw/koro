package koro

import android.content.res.Configuration
import android.graphics.Paint
import android.graphics.Typeface
import android.graphics.fonts.Font
import android.graphics.fonts.SystemFonts
import android.graphics.text.TextRunShaper
import androidx.activity.ComponentActivity
import androidx.compose.ui.test.assertIsNotEnabled
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.font.createFontFamilyResolver
import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.junit4.StateRestorationTester
import androidx.compose.ui.test.junit4.v2.createAndroidComposeRule
import androidx.compose.ui.test.onNodeWithContentDescription
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import androidx.compose.ui.semantics.SemanticsActions
import androidx.compose.ui.test.performSemanticsAction
import androidx.compose.ui.test.performScrollTo
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Assume.assumeTrue
import org.junit.Rule
import org.junit.Test

class ReaderStyleTest {
    @get:Rule val compose = createAndroidComposeRule<ComponentActivity>()

    private fun unadjustedResolver() = createFontFamilyResolver(
        compose.activity.createConfigurationContext(Configuration().apply { fontWeightAdjustment = 0 }),
    )

    @Test fun notoSerifUsesTheSystemSerifFallbackForChinese() {
        val family = ReaderFont.available.find { it.name == "Noto Serif" }
        assumeTrue(family != null)
        fun glyphFace(typeface: Typeface): Pair<String?, Int> {
            val paint = Paint().apply {
                this.typeface = typeface
                textLocale = java.util.Locale.SIMPLIFIED_CHINESE
            }
            val glyphs = TextRunShaper.shapeTextRun("漢", 0, 1, 0, 1, 0f, 0f, false, paint)
            val font = glyphs.getFont(0)
            return font.file?.path to font.ttcIndex
        }
        val serif = glyphFace(Typeface.SERIF)
        assumeTrue(serif != glyphFace(Typeface.SANS_SERIF))
        val resolved = unadjustedResolver().resolve(requireNotNull(family).font).value as Typeface
        assertEquals(serif, glyphFace(resolved))
    }

    @Test fun singleFallbackFontDisablesPicker() {
        val fonts = ReaderFont.discover(emptyList())
        val initial = ReaderStyle(family = fonts.single())
        compose.setContent {
            KoroTheme(Appearance.Light) { StylePicker(initial, "Sample", { 0 }, fonts) {} }
        }
        compose.onNodeWithText(initial.family.name).assertIsNotEnabled()
    }

    @Test fun normalWidthAndRegularWeightDoNotDependOnDiscoveryOrder() {
        val source = SystemFonts.getAvailableFonts().firstOrNull {
            FontInfo(it.buffer.duplicate(), it.ttcIndex).name() == "Roboto Flex"
        }
        assumeTrue(source != null)
        fun variant(width: Int) = Font.Builder(requireNotNull(source))
            .setFontVariationSettings("'wdth' $width, 'wght' 162").setWeight(400).build()
        val variants = listOf(variant(75), variant(100))
        val resolver = unadjustedResolver()
        for (order in listOf(variants, variants.reversed())) {
            val family = ReaderFont.discover(order).single()
            assertEquals("Roboto Flex", family.name)
            val paint = Paint().apply {
                typeface = resolver.resolve(family.font, FontWeight.Normal).value as Typeface
            }
            val glyphs = TextRunShaper.shapeTextRun("A", 0, 1, 0, 1, 0f, 0f, false, paint)
            val axes = glyphs.getFont(0).axes.orEmpty().associate { it.tag to it.styleValue }
            assertEquals(100f, axes["wdth"])
            assertEquals(400f, axes["wght"])
        }
    }

    @Test fun mediumIsOnlyOfferedAtTheRegularWidth() {
        val source = SystemFonts.getAvailableFonts().firstOrNull {
            val info = FontInfo(it.buffer.duplicate(), it.ttcIndex)
            info.name() == "Noto Serif" && info.weights() == null && it.style.weight == 400 && it.style.slant == 0
        }
        assumeTrue(source != null)
        fun variant(width: Int, weight: Int) = Font.Builder(requireNotNull(source))
            .setFontVariationSettings("'wdth' $width").setWeight(weight).build()
        val medium = variant(75, 500)
        fun choices(width: Int) = ReaderFont.discover(listOf(medium, variant(width, 400))).single().weights
        assertEquals(listOf(Weight.Regular), choices(100))
        assertEquals(listOf(Weight.Regular, Weight.Medium), choices(75))
    }

    @Test fun selectedWeightsResolveAndSurviveSaving() {
        val resolver = unadjustedResolver()
        for (family in ReaderFont.available) {
            val strong = resolver.resolve(family.font, FontWeight.Bold).value as Typeface
            for (weight in family.weights) {
                val style = ReaderStyle(family = family, weight = weight)
                assertEquals(style, ReaderStyle.from(style.values()))
                val resolved = resolver.resolve(family.font, weight.font).value as Typeface
                assertEquals(family.name, weight.font.weight, resolved.weight)
                assertTrue(family.name, strong.weight > resolved.weight)
                assertTrue(family.name, style.textStyle(1).fontWeight!! > weight.font)
            }
        }
    }

    @Test fun restoringTheSheetKeepsTheDraftAndSampleUntilDismissal() {
        val restoration = StateRestorationTester(compose)
        val initial = ReaderStyle(size = 23, spacing = 165)
        assumeTrue(ReaderFont.available.size > 1)
        val other = ReaderFont.available.first { it != initial.family }
        var saved: ReaderStyle? = null
        var place = 0
        val text = "First line. Next line."
        restoration.setContent {
            ReaderMenu(initial, text, { place }, chapters = null) { saved = it }
        }
        compose.onNodeWithContentDescription("Reader options").performClick()
        compose.onNodeWithText("Reading style").performClick()
        compose.onNodeWithText(initial.family.name).performClick()
        compose.onNodeWithText(other.name).performClick()
        compose.onNodeWithText(text).assertIsDisplayed()
        compose.runOnIdle { place = text.indexOf("Next") }
        restoration.emulateSavedInstanceStateRestore()
        compose.onNodeWithText(text).assertIsDisplayed()
        compose.onNodeWithText(other.name).assertIsDisplayed()
        compose.runOnIdle { assertNull(saved) }
        compose.onNodeWithText("Done").performClick()
        compose.runOnIdle { assertEquals(initial.copy(family = other), saved) }
        compose.onNodeWithContentDescription("Reader options").performClick()
        compose.onNodeWithText("Reading style").performClick()
        compose.onNodeWithText("Next line.").assertIsDisplayed()
    }

    @Test fun resettingColorsKeepsTypographyAndTheOtherPalette() {
        val initial = ReaderStyle(size = 23, light = ReaderColors(0, 0, 0), dark = ReaderColors(10, 20, 30))
        var saved: ReaderStyle? = null
        compose.setContent {
            KoroTheme(Appearance.Dark) { StylePicker(initial, "Sample", { 0 }) { saved = it } }
        }
        compose.onNodeWithText("Reset colors").performScrollTo().performClick()
        compose.onNodeWithText("Reset").performClick()
        compose.onNodeWithText("Sample").assertIsDisplayed()
        compose.onNodeWithText("Done").performClick()
        compose.runOnIdle { assertEquals(initial.copy(dark = ReaderColors.Dark), saved) }
    }

    @Test fun cancelDiscardsSliderChanges() {
        val initial = ReaderStyle()
        var saved: ReaderStyle? = null
        compose.setContent {
            KoroTheme(Appearance.Light) { StylePicker(initial, "Sample", { 0 }) { saved = it } }
        }
        compose.onNodeWithContentDescription("Warmth").performScrollTo()
            .performSemanticsAction(SemanticsActions.SetProgress) { it(-42f) }
        compose.onNodeWithText("-42%").assertIsDisplayed()
        compose.onNodeWithText("Cancel").performClick()
        compose.runOnIdle { assertEquals(initial, saved) }
    }
}
