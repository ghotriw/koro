package koro

import androidx.activity.ComponentActivity
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.ui.semantics.ProgressBarRangeInfo
import androidx.compose.ui.semantics.SemanticsProperties
import androidx.compose.ui.test.assertIsEnabled
import androidx.compose.ui.test.hasContentDescription
import androidx.compose.ui.test.hasText
import androidx.compose.ui.test.junit4.v2.createAndroidComposeRule
import androidx.compose.ui.test.onNodeWithContentDescription
import androidx.compose.ui.test.performClick
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import java.io.File
import java.util.UUID
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Assume.assumeTrue
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import uniffi.koro.FolderProperties
import uniffi.koro.KoroLibrary
import uniffi.koro.KoroModels
import uniffi.koro.PlayerState
import uniffi.koro.Speech

/** Phonon speaks a text in the reader, with all of the app but the sound that is heard. `MODELS=FOLDER scripts/test-android.sh emulator`. */
@RunWith(AndroidJUnit4::class)
class SpokenTest {
    @get:Rule val compose = createAndroidComposeRule<ComponentActivity>()

    private val context = InstrumentationRegistry.getInstrumentation().targetContext
    private val folder = File(context.cacheDir, UUID.randomUUID().toString())

    @Test fun aTextIsSpoken() {
        val models = InstrumentationRegistry.getArguments().getString("models")
        assumeTrue("MODELS names no folder", models != null)
        setThreads()
        val library = LibraryModel(
            object : LibrarySource {
                override fun open() = Core(KoroLibrary.open(folder.path), KoroModels(models!!))
                override fun startOver() = open()
            },
            SystemSound(context, isMuted = true),
            object : PlayerSettings {
                override var rate: Double? = null
                override var showsRemainingTime = false
                override var voice: Speech? = null
            },
            CoroutineScope(Dispatchers.Main),
        )
        compose.runOnUiThread { library.open() }
        val text = "The first sentence is short. The second one has a few words more, and a pause in it. The third one ends the text."
        val entry = runBlocking {
            library.ask { it.addEntry(it.addFolder(FolderProperties("Folder", "folder.fill", true), null, null), "Spoken", text) }
        }
        val playback = library.player.reader()
        compose.setContent {
            CompositionLocalProvider(LocalLibrary provides library) { ReaderScreen(Opening(entry, isBook = false), playback, {}, {}) }
        }
        val player = library.player
        fun button(name: String) =
            compose.waitUntil(10_000) { compose.onAllNodes(hasContentDescription(name)).fetchSemanticsNodes().isNotEmpty() }
        fun share() = compose.onNodeWithContentDescription("Chapter progress").fetchSemanticsNode()
            .config[SemanticsProperties.ProgressBarRangeInfo].let(ProgressBarRangeInfo::current)

        button("Play")
        compose.onNodeWithContentDescription("Play").performClick()
        compose.waitUntil(60_000) { player.held.state == PlayerState.Playing && share() > 0 }
        compose.waitUntil(5000) { compose.onAllNodes(hasText("Preparing speech…")).fetchSemanticsNodes().isEmpty() }
        compose.onNodeWithContentDescription("Skip forward 10 seconds").assertIsEnabled()

        compose.onNodeWithContentDescription("Pause").performClick()
        button("Play")
        val (rests, word) = share() to player.word
        Thread.sleep(1000)
        assertEquals(rests, share())
        assertEquals(word, player.word)
        assertTrue("$rests", rests < 0.5)

        compose.onNodeWithContentDescription("Play").performClick()
        compose.waitUntil(30_000) { player.held.state == PlayerState.Finished }
        // The screen follows a moment later.
        compose.waitUntil(5000) { share() == 1f }
        folder.deleteRecursively()
    }
}
