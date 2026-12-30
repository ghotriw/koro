package koro

import androidx.activity.ComponentActivity
import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.junit4.StateRestorationTester
import androidx.compose.ui.test.junit4.v2.createAndroidComposeRule
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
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
            StylePicker(initial, text, { place }) { saved = it }
        }
        compose.onNodeWithText("Aa").performClick()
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
        compose.onNodeWithText("Aa").performClick()
        compose.onNodeWithText("Next line.").assertIsDisplayed()
    }
}
