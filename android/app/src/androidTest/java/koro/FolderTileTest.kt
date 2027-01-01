package koro

import androidx.activity.ComponentActivity
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.width
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.semantics.SemanticsActions
import androidx.compose.ui.test.junit4.v2.createAndroidComposeRule
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.text.TextLayoutResult
import androidx.compose.ui.unit.Density
import androidx.compose.ui.unit.dp
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test

class FolderTileTest {
    @get:Rule val compose = createAndroidComposeRule<ComponentActivity>()

    /** The name on a tile of a width and a size of text that do not depend on the device. */
    private fun layout(name: String): TextLayoutResult {
        compose.setContent {
            CompositionLocalProvider(LocalDensity provides Density(2f, 1f)) {
                Box(Modifier.width(160.dp)) { FolderArt(name, null, "folder.fill", false, "", 0u, waiting = false) }
            }
        }
        val found = mutableListOf<TextLayoutResult>()
        compose.runOnIdle {}
        val node = compose.onNodeWithText(name).fetchSemanticsNode()
        compose.runOnUiThread { node.config[SemanticsActions.GetTextLayoutResult].action!!(found) }
        return found.single()
    }

    private fun lines(name: String, layout: TextLayoutResult) =
        (0 until layout.lineCount).map { name.substring(layout.getLineStart(it), layout.getLineEnd(it)) }

    /** In sp, from the distance of two lines: the layout does not name a size that was found for it. */
    private fun size(layout: TextLayoutResult) = (layout.getLineBaseline(1) - layout.getLineBaseline(0)) / 1.2f / 2

    @Test fun aLongWordGetsSmallerInsteadOfBreaking() {
        val name = "Восстановленный переполох"
        val layout = layout(name)
        assertEquals(listOf("Восстановленный ", "переполох"), lines(name, layout))
        assertTrue(size(layout) < 19)
    }

    @Test fun aNameWithoutSpacesWrapsAtItsFullSize() {
        val name = "日本近代文学の歩みと作家"
        val layout = layout(name)
        assertTrue(layout.lineCount > 1)
        assertEquals(20f, size(layout), 0.5f)
    }
}
