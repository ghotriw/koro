package koro

import androidx.activity.ComponentActivity
import androidx.compose.ui.test.assertCountEquals
import androidx.compose.ui.test.assertHasNoClickAction
import androidx.compose.ui.test.junit4.v2.createAndroidComposeRule
import androidx.compose.ui.test.onAllNodesWithText
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import org.junit.Rule
import org.junit.Test

class BookDescriptionTest {
    @get:Rule val compose = createAndroidComposeRule<ComponentActivity>()

    @Test fun aShortDescriptionNeedsNoButton() {
        compose.setContent { BookDescription("A story.") }
        compose.onNodeWithText("A story.").assertHasNoClickAction()
    }

    @Test fun tappingATruncatedDescriptionOpensTheWholeText() {
        val text = "One\nTwo\nThree\nFour"
        compose.setContent { BookDescription(text) }
        compose.onNodeWithText(text).performClick()
        compose.onAllNodesWithText(text).assertCountEquals(2)
    }
}
