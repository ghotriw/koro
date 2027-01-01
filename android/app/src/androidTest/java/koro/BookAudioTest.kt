package koro

import androidx.activity.ComponentActivity
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.mutableStateOf
import androidx.compose.ui.test.hasContentDescription
import androidx.compose.ui.test.hasText
import androidx.compose.ui.test.junit4.v2.createAndroidComposeRule
import androidx.compose.ui.test.onNodeWithContentDescription
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import java.io.File
import java.util.UUID
import java.util.zip.ZipEntry
import java.util.zip.ZipOutputStream
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertEquals
import org.junit.Assume.assumeTrue
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import uniffi.koro.AudioOrigin
import uniffi.koro.AudioState
import uniffi.koro.ButtonSource
import uniffi.koro.ImportListener
import uniffi.koro.ImportRequest
import uniffi.koro.ImportStep
import uniffi.koro.KoroLibrary
import uniffi.koro.KoroModels
import uniffi.koro.PlayerButton
import uniffi.koro.PlayerState
import uniffi.koro.RecordingFormat
import uniffi.koro.Speech

/** Phonon makes the audio of a book, which then plays. With the model `aligner` in the folder too it is then aligned as a recording. `MODELS=FOLDER scripts/test-android.sh emulator`. */
@RunWith(AndroidJUnit4::class)
class BookAudioTest {
    @get:Rule val compose = createAndroidComposeRule<ComponentActivity>()

    private val context = InstrumentationRegistry.getInstrumentation().targetContext
    private val folder = File(context.cacheDir, UUID.randomUUID().toString()).apply { mkdirs() }

    @Test fun aBookIsMadeAndPlays() {
        val models = InstrumentationRegistry.getArguments().getString("models")
        assumeTrue("MODELS names no folder", models != null)
        setThreads()
        val library = LibraryModel(
            object : LibrarySource {
                override fun open() = Core(KoroLibrary.open(File(folder, "library").path), KoroModels(models!!))
                override fun startOver() = open()
            },
            SystemSound(context, isMuted = true),
            object : PlayerSettings {
                override var rate: Double? = null
                override var showsRemainingTime = false
                override var voice: Speech? = null
            },
            CoroutineScope(Dispatchers.Main),
        ) { freeSpace(context, context.filesDir) }
        compose.runOnUiThread { library.open() }
        val book = runBlocking {
            val request = ImportRequest(epub().path, "book.epub", null, library.player.voice)
            library.ask { it.importBook(request, listener) }.folder
        }
        val playback = library.player.reader()
        val showsAudio = mutableStateOf(true)
        val shown = mutableStateOf(book)
        val read = mutableStateOf(playback)
        compose.setContent {
            CompositionLocalProvider(LocalLibrary provides library) {
                if (showsAudio.value) BookAudioScreen(shown.value) {} else ReaderScreen(Opening(shown.value, isBook = true), read.value, {}, {})
            }
        }
        fun appears(text: String, wait: Long = 10_000) =
            compose.waitUntil(wait) { compose.onAllNodes(hasText(text, substring = true)).fetchSemanticsNodes().isNotEmpty() }
        appears("0 of 2 chapters are ready")
        compose.onNodeWithContentDescription("Generate").performClick()
        compose.onNodeWithText("Generate all").performClick()
        appears("Generating", 60_000)
        appears("2 of 2 chapters are ready", 180_000)
        val entries = runBlocking { library.ask { it.entries(book) } }
        for (entry in entries) {
            assertEquals("phonon:Teddy", (entry.audioOrigin as AudioOrigin.Generated).voice)
            assertEquals(true, entry.audio is AudioState.Here)
        }

        compose.runOnUiThread { showsAudio.value = false }
        compose.waitUntil(10_000) { compose.onAllNodes(hasContentDescription("Play")).fetchSemanticsNodes().isNotEmpty() }
        compose.onNodeWithContentDescription("Play").performClick()
        // Only audio has a length at once.
        compose.waitUntil(10_000) { library.player.held.state == PlayerState.Playing && (playback.progress.duration ?: 0.0) > 3 }
        compose.waitUntil(20_000) { library.player.word != null }
        compose.onNodeWithContentDescription("Pause").performClick()

        // Removed on a pause, the audio of the other chapter is made again as if there never was any.
        val other = entries.first { it.title == "Two" }
        compose.runOnUiThread { showsAudio.value = true }
        appears("2 of 2 chapters are ready")
        compose.onNodeWithContentDescription("Select Two").performClick()
        compose.onNodeWithContentDescription("Generate").performClick()
        compose.onNodeWithText("Remove selected audio (1)…").performClick()
        appears("You can generate it again.")
        compose.onNodeWithText("Remove audio").performClick()
        appears("1 of 2 chapters are ready")
        appears("No audio")
        assertEquals(false, File((other.audio as AudioState.Here).v1).exists())
        compose.onNodeWithContentDescription("Generate").performClick()
        compose.onNodeWithText("Generate all").performClick()
        appears("2 of 2 chapters are ready", 60_000)

        // The speech of the first chapter is a recording for the same book without audio, and Play has it aligned.
        if (!File(models, "aligner").exists()) return
        val spoken = entries.first { it.title == "One" }
        val file = File((spoken.audio as AudioState.Here).v1)
        val again = runBlocking {
            val request = ImportRequest(epub().path, "book.epub", null, library.player.voice)
            library.ask { it.importBook(request, listener) }.folder
        }
        val chapter = runBlocking { library.ask { it.entries(again) } }.first { it.title == "One" }
        compose.runOnUiThread {
            library.player.press(PlayerButton.Close, ButtonSource.MiniPlayer)
            library.chooseRecording(chapter.id, RecordingFormat(1.25, 64_000u, false), null, File(folder, "copy")) { file.copyTo(it); "One.m4a" }
            shown.value = again
            showsAudio.value = true
        }
        appears("One.m4a · 1.25×")
        val reader = library.player.reader()
        compose.runOnUiThread {
            read.value = reader
            showsAudio.value = false
        }
        compose.waitUntil(10_000) { compose.onAllNodes(hasContentDescription("Play")).fetchSemanticsNodes().isNotEmpty() }
        compose.onNodeWithContentDescription("Play").performClick()
        appears("Aligning")
        // It plays by itself once it is aligned, faster than the speech was.
        compose.waitUntil(60_000) { library.player.held.state == PlayerState.Playing && library.player.word != null }
        assertEquals(chapter.id, library.player.held.entry)
        assertEquals("One.m4a", (runBlocking { library.ask { it.entry(chapter.id) } }.audioOrigin as AudioOrigin.UserFile).name)
        val words = listOf(spoken, chapter).map { entry -> runBlocking { library.ask { it.words(entry.id) } } }
        assertEquals(words[0].size, words[1].size)
        for ((old, new) in words[0].zip(words[1])) assertEquals("${old.startOffset}", old.start / 1.25, new.start, 0.15)
        compose.onNodeWithContentDescription("Pause").performClick()

        val recording = File((runBlocking { library.ask { it.entry(chapter.id) } }.audio as AudioState.Here).v1)
        compose.runOnUiThread { showsAudio.value = true }
        appears("Your recording")
        compose.onAllNodes(hasContentDescription("More"))[0].performClick()
        compose.onNodeWithText("Delete recording…").performClick()
        appears("Koro cannot bring it back.")
        compose.onNodeWithText("Delete recording").performClick()
        compose.waitUntil(10_000) { compose.onAllNodes(hasText("Your recording", substring = true)).fetchSemanticsNodes().isEmpty() }
        assertEquals(false, recording.exists())
    }

    private val listener = object : ImportListener {
        override fun progress(step: ImportStep, share: Double) = true
        override fun cover(image: String): ByteArray? = null
    }

    private fun epub(): File {
        fun page(body: String) = """<html xmlns="http://www.w3.org/1999/xhtml" xmlns:epub="http://www.idpf.org/2007/ops"><head><title>t</title></head><body>$body</body></html>"""
        val one = "<h1>One</h1><p>The lamp on the pier was lit before the sun had gone down. Anna watched the boats come in.</p>"
        val two = "<h1>Two</h1><p>When the last one was tied up, the wind turned, and the smell of rain came over the water.</p>"
        val files = listOf(
            "mimetype" to "application/epub+zip",
            "META-INF/container.xml" to """<container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container"><rootfiles><rootfile full-path="c.opf" media-type="application/oebps-package+xml"/></rootfiles></container>""",
            "c.opf" to """<package xmlns="http://www.idpf.org/2007/opf" version="3.0" unique-identifier="i"><metadata xmlns:dc="http://purl.org/dc/elements/1.1/"><dc:identifier id="i">1</dc:identifier><dc:title>The Pier</dc:title><dc:language>en</dc:language></metadata><manifest><item id="a" href="a.xhtml" media-type="application/xhtml+xml"/><item id="b" href="b.xhtml" media-type="application/xhtml+xml"/><item id="n" href="n.xhtml" media-type="application/xhtml+xml" properties="nav"/></manifest><spine><itemref idref="a"/><itemref idref="b"/></spine></package>""",
            "n.xhtml" to page("""<nav epub:type="toc"><ol><li><a href="a.xhtml">One</a></li><li><a href="b.xhtml">Two</a></li></ol></nav>"""),
            "a.xhtml" to page(one), "b.xhtml" to page(two),
        )
        val file = File(folder, "book.epub")
        ZipOutputStream(file.outputStream()).use { zip ->
            for ((name, text) in files) { zip.putNextEntry(ZipEntry(name)); zip.write(text.toByteArray()); zip.closeEntry() }
        }
        return file
    }
}
