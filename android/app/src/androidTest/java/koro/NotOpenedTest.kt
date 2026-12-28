package koro

import androidx.activity.ComponentActivity
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.ui.test.junit4.v2.createAndroidComposeRule
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import androidx.compose.ui.test.performScrollTo
import androidx.test.ext.junit.runners.AndroidJUnit4
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import org.junit.Assert.assertEquals
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import uniffi.koro.LibraryException

@RunWith(AndroidJUnit4::class)
class NotOpenedTest {
    @get:Rule val compose = createAndroidComposeRule<ComponentActivity>()

    /** However long the reason is, and however small the screen. */
    @Test fun aLibraryThatCannotBeOpenedCanBeTriedAgain() {
        val failure = LibraryException.Failed("The disk does not answer. ".repeat(200))
        var attempts = 0
        val source = object : LibrarySource {
            override fun open(): Core { attempts += 1; throw failure }
            override fun startOver() = open()
        }
        val library = LibraryModel(source, SystemSound(compose.activity), StoredSettings(compose.activity), CoroutineScope(Dispatchers.Main))
        compose.setContent { CompositionLocalProvider(LocalLibrary provides library) { NotOpened(failure) } }
        compose.onNodeWithText("Try again").performScrollTo().performClick()
        compose.waitUntil(5000) { library.failure != null }
        assertEquals(1, attempts)
    }
}
