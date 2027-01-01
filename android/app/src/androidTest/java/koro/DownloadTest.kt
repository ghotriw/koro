package koro

import android.app.DownloadManager
import androidx.activity.ComponentActivity
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.test.hasContentDescription
import androidx.compose.ui.test.hasText
import androidx.compose.ui.test.junit4.v2.createAndroidComposeRule
import androidx.compose.ui.test.onNodeWithContentDescription
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import androidx.compose.ui.test.performScrollTo
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import java.io.File
import java.util.UUID
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.cancel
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
import uniffi.koro.PlayerEvent
import uniffi.koro.PlayerState
import uniffi.koro.Speech

/** With `DOWNLOADS=1 scripts/test-android.sh emulator` also downloads the voices from where they are published. */
@RunWith(AndroidJUnit4::class)
class DownloadTest {
    @get:Rule val compose = createAndroidComposeRule<ComponentActivity>()

    private val context = InstrumentationRegistry.getInstrumentation().targetContext
    private val name = UUID.randomUUID().toString()
    private val folder = File(context.cacheDir, name)
    private val files = File(context.getExternalFilesDir(null), name)

    @Test fun theVoiceDownloadAppearsAboveThePlayer() = playWithoutVoices(download = false)

    @Test fun whatWaitsForTheVoicesIsSpokenOnceTheyAreHere() {
        assumeTrue("DOWNLOADS is not set", InstrumentationRegistry.getArguments().getString("downloads") != null)
        playWithoutVoices(download = true)
    }

    private fun playWithoutVoices(download: Boolean) {
        setThreads()
        val core by lazy { KoroModels(files.path) }
        val library = LibraryModel(
            object : LibrarySource {
                override fun open() = Core(KoroLibrary.open(folder.path), core)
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
        fun models(scope: CoroutineScope) = ModelsModel(
            SystemDownloads(context), { freeSpace(context, context.getExternalFilesDir(null)!!) }, scope,
            enginesChanged = { library.player.send(PlayerEvent.EnginesChanged(it)) },
        ) { core }
        val first = CoroutineScope(Dispatchers.Main)
        var models by mutableStateOf<ModelsModel?>(null)
        compose.runOnUiThread {
            library.open()
            models = models(first)
        }
        val entry = runBlocking {
            library.ask { it.addEntry(it.addFolder(FolderProperties("Folder", "folder.fill", true), null, null), "Spoken", "One sentence. And another.") }
        }
        val playback = library.player.reader()
        compose.setContent {
            CompositionLocalProvider(LocalLibrary provides library, LocalModels provides models) {
                Column {
                    Box(Modifier.weight(1f)) { ReaderScreen(Opening(entry, isBook = false), playback, {}, {}) }
                    Box(Modifier.weight(1f)) { SettingsScreen({}, Appearance.System) {} }
                }
            }
        }
        // `SystemDownloads.all` also tidies up, and would disturb the model.
        fun count() = context.getSystemService(DownloadManager::class.java).query(DownloadManager.Query()).use { it.count }
        fun status() = models?.statuses?.get("phonon")
        fun texts(text: String) = compose.onAllNodes(hasText(text)).fetchSemanticsNodes().size

        compose.waitUntil(10_000) { compose.onAllNodes(hasContentDescription("Play")).fetchSemanticsNodes().isNotEmpty() }
        compose.onNodeWithContentDescription("Play").performClick()
        // Beside the player and in the settings.
        compose.waitUntil(10_000) { library.player.held.waitsForModel && texts("Download") == 3 }
        val offer = compose.onAllNodes(hasText("Download"))[0].fetchSemanticsNode().boundsInRoot
        val slider = compose.onNodeWithContentDescription("Chapter progress").fetchSemanticsNode().boundsInRoot
        assertTrue(offer.height > 0 && offer.bottom < slider.top)
        assertEquals(0, texts("The voice is not on this device yet"))
        if (!download) {
            first.cancel()
            folder.deleteRecursively()
            files.deleteRecursively()
            return
        }
        compose.onAllNodes(hasText("Download"))[0].performClick()
        // Once a file is here, or there would be nothing to go on from.
        compose.waitUntil(60_000) { files.walk().any { it.extension == "safetensors" } }
        compose.onAllNodes(hasText("Cancel"))[0].performClick()
        compose.waitUntil(10_000) { status() is ModelsModel.Status.Cancelled }
        assertEquals(0, count())

        compose.onAllNodes(hasText("Continue"))[0].performClick()
        compose.waitUntil(10_000) { status() is ModelsModel.Status.Loading && count() > 0 }
        // As if the app had ended. The system goes on, and the next one finds it.
        compose.runOnUiThread {
            first.cancel()
            models = null
        }
        Thread.sleep(3000)
        compose.runOnUiThread { models = models(CoroutineScope(Dispatchers.Main)) }
        compose.waitUntil(120_000) {
            (status() as? ModelsModel.Status.Failed)?.let { throw AssertionError(it.reason) }
            status() is ModelsModel.Status.Installed
        }
        compose.waitUntil(60_000) { library.player.held.state.let { it == PlayerState.Playing || it == PlayerState.Finished } }
        assertEquals(0, count())
        assertTrue(context.getExternalFilesDir("Downloads")!!.list()!!.isEmpty())

        compose.waitUntil(30_000) { library.player.held.state == PlayerState.Finished }
        compose.onNodeWithText("Delete").performScrollTo().performClick()
        compose.onAllNodes(hasText("Delete"))[1].performClick()
        // It is free once the last call has ended.
        compose.waitUntil(20_000) { status() is ModelsModel.Status.Missing || models?.problem != null }
        assertEquals(null, models?.problem)
        folder.deleteRecursively()
        files.deleteRecursively()
    }
}
