package koro

import androidx.activity.ComponentActivity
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
import org.junit.Rule
import org.junit.Test

class ReaderStyleTest {
    @get:Rule val compose = createAndroidComposeRule<ComponentActivity>()

    @Test fun restoringTheSheetKeepsTheDraftAndSampleUntilDismissal() {
        val restoration = StateRestorationTester(compose)
        val initial = ReaderStyle(size = 23, spacing = 165)
        var saved: ReaderStyle? = null
        var place = 0
        val text = "First line. Next line."
        restoration.setContent {
            ReaderMenu(initial, text, { place }, chapters = null) { saved = it }
        }
        compose.onNodeWithContentDescription("Reader options").performClick()
        compose.onNodeWithText("Reading style").performClick()
        compose.onNodeWithText("Serif").performClick()
        compose.onNodeWithText("Sans").performClick()
        compose.onNodeWithText(text).assertIsDisplayed()
        compose.runOnIdle { place = text.indexOf("Next") }
        restoration.emulateSavedInstanceStateRestore()
        compose.onNodeWithText(text).assertIsDisplayed()
        compose.onNodeWithText("Sans").assertIsDisplayed()
        compose.runOnIdle { assertNull(saved) }
        compose.onNodeWithText("Done").performClick()
        compose.runOnIdle { assertEquals(initial.copy(family = Typeface.Sans), saved) }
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
