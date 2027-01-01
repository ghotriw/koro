package koro

import android.graphics.Bitmap
import android.view.accessibility.AccessibilityNodeInfo
import androidx.activity.ComponentActivity
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.size
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.graphics.toPixelMap
import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.isToggleable
import androidx.compose.ui.test.assertIsNotEnabled
import androidx.compose.ui.test.assertTextContains
import androidx.compose.ui.test.captureToImage
import androidx.compose.ui.test.click
import androidx.compose.ui.test.hasContentDescription
import androidx.compose.ui.test.hasScrollToIndexAction
import androidx.compose.ui.test.hasSetTextAction
import androidx.compose.ui.test.hasText
import androidx.compose.ui.test.junit4.v2.createAndroidComposeRule
import androidx.compose.ui.test.onNodeWithContentDescription
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.longClick
import androidx.compose.ui.test.performClick
import androidx.compose.ui.test.performScrollTo
import androidx.compose.ui.test.performTextInput
import androidx.compose.ui.test.performTouchInput
import androidx.compose.ui.test.swipe
import androidx.compose.ui.unit.DpSize
import androidx.compose.ui.unit.dp
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import java.io.File
import java.io.IOException
import java.util.UUID
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.zip.ZipEntry
import java.util.zip.ZipOutputStream
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Assume.assumeTrue
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import uniffi.koro.FolderProperties
import uniffi.koro.ImportListener
import uniffi.koro.ImportRequest
import uniffi.koro.ImportStep
import uniffi.koro.KoroLibrary
import uniffi.koro.KoroLibraryInterface
import uniffi.koro.KoroModels
import uniffi.koro.KoroPlayer
import uniffi.koro.NewNote
import uniffi.koro.NotesScope
import uniffi.koro.OpeningPlace
import uniffi.koro.ReadingPlace
import uniffi.koro.Speech
import uniffi.koro.TextChange

/** The reader with the core, on a device. */
@RunWith(AndroidJUnit4::class)
class ReaderTest {
    @get:Rule val compose = createAndroidComposeRule<ComponentActivity>()

    private val folder = File(InstrumentationRegistry.getInstrumentation().targetContext.cacheDir, UUID.randomUUID().toString())
    /** Why the text of a book cannot be read. */
    @Volatile private var unreadable: String? = null
    private val adding = CountDownLatch(1)
    private val resumeAdd = CountDownLatch(1)
    @Volatile private var holdAdd = false
    private val library = LibraryModel(
        object : LibrarySource {
            override fun open(): Core {
                val core = KoroLibrary.open(folder.path)
                val library = object : KoroLibraryInterface by core {
                    override fun addEntryWithId(folder: String, title: String, markdown: String, id: String): String {
                        if (holdAdd) {
                            adding.countDown()
                            check(resumeAdd.await(15, TimeUnit.SECONDS))
                        }
                        return core.addEntryWithId(folder, title, markdown, id)
                    }
                    override fun openBook(id: String, place: OpeningPlace) =
                        unreadable?.let { throw IOException(it) } ?: core.openBook(id, place)
                }
                return Core(library, KoroPlayer(core, KoroModels(File(folder, "Models").path)))
            }
            override fun startOver() = Core(KoroLibrary.startOver(folder.path), KoroModels(File(folder, "Models").path))
        },
        SystemSound(InstrumentationRegistry.getInstrumentation().targetContext, isMuted = true),
        object : PlayerSettings {
            override var rate: Double? = null
            override var showsRemainingTime = false
            override var voice: Speech? = null
        },
        CoroutineScope(Dispatchers.Main),
    )
    private lateinit var book: String
    private var entry = ""
    private var showLibrary by mutableStateOf(false)
    private var opening by mutableStateOf<Opening?>(null)
    /** The part of the screen it has, as when it shares it with another app; all of it at first. */
    private var area by mutableStateOf<DpSize?>(null)

    @Before fun importTheBook() {
        folder.mkdirs()
        val file = File(folder.parentFile, "${folder.name}.epub")
        val words = "Lorem ipsum dolor sit amet consectetur adipiscing elit sed do eiusmod tempor. ".repeat(12)
        val filler = "<p>$words</p>".repeat(8)
        writeBook(
            file,
            "one" to "<p><a href=\"two.xhtml#mid\">MIDDLE</a></p>$filler",
            "two" to "<p>SECOND</p>$filler<p>$words<span id=\"mid\">TARGET</span> $words</p>$filler",
            "three" to "",
            "four" to "<p>FOUR</p><p>" + (0..<40).joinToString(" ") { "<a href=\"${if (it == 1) "two" else "one"}.xhtml\">here</a>" } + "</p>$filler",
            "aux" to "<p>AUX</p>",
            "picture" to "<p>BEFORE</p><p><img src=\"tall.png\" alt=\"Tall\"/></p><p>AFTER</p>$filler",
        )
        compose.runOnUiThread { library.open() }
        // Without a library every question to it would wait for ever.
        compose.waitUntil(10_000) { library.folders != null || library.failure != null }
        library.failure?.let { throw AssertionError("The library did not open", it) }
        book = runBlocking {
            library.ask {
                it.importBook(ImportRequest(file.path, null, null, null), object : ImportListener {
                    override fun progress(step: ImportStep, share: Double) = true
                    override fun cover(image: String): ByteArray? = null
                }).folder
            }
        }
        file.delete()
        compose.setContent {
            CompositionLocalProvider(LocalLibrary provides library) {
                val screens = androidx.compose.runtime.saveable.rememberSaveableStateHolder()
                if (showLibrary) screens.SaveableStateProvider("library") {
                    val importer = remember { BookImporter(compose.activity, library, CoroutineScope(Dispatchers.Main)) }
                    CompositionLocalProvider(LocalImporter provides importer) {
                        var parent by androidx.compose.runtime.saveable.rememberSaveable { mutableStateOf<String?>(null) }
                        LibraryScreen(parent, { parent = (it as FolderRoute).id }, { parent = null })
                    }
                }
                // As in the app, a text that is opened from another has a screen of its own.
                key(opening) {
                    opening?.let {
                        val playback = remember { library.player.reader() }
                        DisposableEffect(Unit) { onDispose { library.player.close(playback) } }
                        Box(area?.let { size -> Modifier.size(size) } ?: Modifier) {
                            ReaderScreen(it, playback, open = { opening = it }, close = { opening = null })
                        }
                    }
                }
            }
        }
    }

    @Test fun restoringAnEditorDuringAddDoesNotOfferASecondSave() {
        val parent = runBlocking { library.askInOrder { it.addFolder(FolderProperties("Writing", "folder.fill", true), null, null) } }
        compose.runOnIdle { showLibrary = true }
        waitFor("Writing")
        compose.onNodeWithText("Writing").performClick()
        compose.onNodeWithContentDescription("Add").performClick()
        compose.onNodeWithText("New entry").performClick()
        waitFor("Markdown")
        compose.onAllNodes(hasSetTextAction())[0].performTextInput("Once")
        compose.onAllNodes(hasSetTextAction())[1].performTextInput("Story")
        holdAdd = true
        try {
            compose.onNodeWithText("Save").performClick()
            assertTrue(adding.await(5, TimeUnit.SECONDS))
            compose.runOnIdle { showLibrary = false }
            compose.waitForIdle()
            compose.runOnIdle { showLibrary = true }
            waitFor("Save")
            compose.onNodeWithText("Save").assertIsNotEnabled()
        } finally {
            resumeAdd.countDown()
        }
        compose.waitUntil(5000) { compose.onAllNodes(hasText("Save")).fetchSemanticsNodes().isEmpty() }
        waitFor("Once")
        assertEquals("Once", runBlocking { library.askInOrder { it.entries(parent).single().title } })
    }

    @Test fun aDeletedDraftIdNeedsANewIdAndALongTitleLeavesTheButtonsVisible() {
        val parent = runBlocking { library.askInOrder { it.addFolder(FolderProperties("Writing", "folder.fill", true), null, null) } }
        val draft = Draft("", title = "A long title ".repeat(400), text = "My body").asNew()
        val deleted = runBlocking { library.askInOrder {
            val id = draft.save(it, parent, null, null)!!
            it.deleteEntry(id)
            id
        } }
        DraftFile(File(compose.activity.noBackupFilesDir, "draft-new-$parent")).write(draft)
        compose.runOnIdle { showLibrary = true }
        waitFor("Writing")
        compose.onNodeWithText("Writing").performClick()
        compose.onNodeWithContentDescription("Add").performClick()
        compose.onNodeWithText("New entry").performClick()
        waitFor("My body")
        compose.onAllNodes(hasSetTextAction())[0].performClick()
        compose.waitForIdle()
        compose.onNodeWithText("Cancel").assertIsDisplayed()
        compose.onNodeWithText("Save").assertIsDisplayed().performClick()
        waitFor("Save as a new entry")
        compose.onNodeWithText("Save as a new entry").performClick()
        compose.waitUntil(5000) { compose.onAllNodes(hasText("Save")).fetchSemanticsNodes().isEmpty() }
        val saved = runBlocking { library.askInOrder { it.entries(parent).single() } }
        assertTrue(saved.id != deleted)
        assertEquals(draft.title.trim(), saved.title)
    }

    @Test fun booksAndFoldersKeepTheirShapes() {
        val title = runBlocking { library.askInOrder {
            it.addFolder(FolderProperties("Square", "folder.fill", true), null, null)
            it.folder(book).name
        } }
        compose.runOnIdle { showLibrary = true }
        waitFor("Square")
        val folder = compose.onNodeWithText("Square").fetchSemanticsNode().size
        val jacket = compose.onNodeWithText(title).fetchSemanticsNode().size
        assertEquals(folder.width, folder.height)
        assertEquals(jacket.width * 1.5, jacket.height.toDouble(), 1.0)
    }

    @Test fun changingOnlyPlaybackLeavesARenameOfASpacedFolderAlone() {
        val props = FolderProperties(" Original ", "folder.fill", true)
        val id = runBlocking { library.askInOrder { it.addFolder(props, null, null) } }
        compose.runOnIdle { showLibrary = true }
        waitFor("Original")
        compose.onNodeWithText(" Original ").performTouchInput { longClick() }
        compose.onNodeWithText("Edit").performClick()
        compose.onNode(isToggleable()).performClick()
        runBlocking { library.askInOrder { it.changeFolder(id, props, props.copy(name = "Other"), null) } }
        compose.onNodeWithText("Save").performClick()
        compose.waitUntil(5000) { library.folders?.any { it.id == id && !it.continuousPlayback } == true }
        assertEquals("Other", runBlocking { library.askInOrder { it.folder(id).name } })
    }

    @Test fun theFolderEditorRestoresTheOriginalPropertiesAfterThePicker() {
        val props = FolderProperties("Original", "folder.fill", true)
        val id = runBlocking { library.askInOrder { it.addFolder(props, null, null) } }
        compose.runOnIdle { showLibrary = true }
        waitFor("Original")
        compose.onNodeWithText("Original").performTouchInput { longClick() }
        compose.onNodeWithText("Edit").performClick()
        compose.onNode(hasSetTextAction()).performTextInput("Mine")
        compose.runOnIdle { showLibrary = false }
        compose.waitForIdle()
        runBlocking { library.askInOrder { it.changeFolder(id, props, props.copy(icon = "globe", continuousPlayback = false), null) } }
        compose.waitUntil(5000) { library.folders?.any { it.id == id && it.icon == "globe" } == true }
        compose.runOnIdle { showLibrary = true }
        waitFor("Save")
        compose.onNode(hasSetTextAction()).assertTextContains("Mine", substring = true)
        compose.onNodeWithText("Save").performClick()
        compose.waitUntil(5000) { library.folders?.any { it.id == id && it.name.contains("Mine") } == true }
        val edited = runBlocking { library.askInOrder { it.folder(id) } }
        assertEquals("globe", edited.icon)
        assertTrue(!edited.continuousPlayback)
    }

    @Test fun aFolderAndAnEntryFromTheLibrary() {
        compose.runOnIdle { showLibrary = true }
        fun click(name: String) {
            waitFor(name)
            compose.onNodeWithText(name).performClick()
        }
        fun add(name: String) {
            compose.onNodeWithContentDescription("Add").performClick()
            click(name)
        }
        add("New folder")
        compose.onNode(hasSetTextAction()).performTextInput("My folder")
        click("Save")
        click("My folder")
        add("New entry")
        waitFor("Markdown")
        compose.onAllNodes(hasSetTextAction())[0].performTextInput("My entry")
        compose.onAllNodes(hasSetTextAction())[1].performTextInput("First version")
        click("Save")
        waitFor("My entry")
        compose.onNodeWithContentDescription("Actions for My entry").performClick()
        click("Edit")
        waitFor("First version")
        compose.onAllNodes(hasSetTextAction())[1].performTextInput("Mine")
        waitFor("Mine")
        val parent = library.folders!!.single { it.name == "My folder" }.id
        val id = runBlocking { library.askInOrder {
            val id = it.entries(parent).single().id
            it.editEntry(id, null, TextChange("First version", "Other"), null)
            id
        } }
        click("Save")
        click("Replace it with mine")
        compose.waitUntil(5000) { runBlocking { library.ask { it.markdown(id).contains("Mine") } } }
        compose.onNodeWithContentDescription("Actions for My entry").performClick()
        click("Mark as Finished")
        compose.waitUntil(5000) { runBlocking { library.ask { it.entry(id).finishedAt != null } } }
        compose.onNodeWithContentDescription("Actions for My entry").performClick()
        click("Mark as Unfinished")
        compose.waitUntil(5000) { runBlocking { library.ask { it.entry(id).finishedAt == null } } }
    }

    @Test fun deletionWhileWritingOffersAnotherEntryAndDiscardClearsTheDraft() {
        val parent = runBlocking { library.askInOrder { core ->
            core.addFolder(FolderProperties("Writing", "folder.fill", true), null, null)
        } }
        val id = runBlocking { library.askInOrder { it.addEntry(parent, "Story", "Original") } }
        compose.runOnIdle { showLibrary = true }
        fun click(name: String) {
            waitFor(name)
            compose.onNodeWithText(name).performClick()
        }
        click("Writing")
        waitFor("Story")
        compose.onNodeWithContentDescription("Actions for Story").performClick()
        click("Edit")
        waitFor("Original")
        compose.onAllNodes(hasSetTextAction())[1].performTextInput("Mine")
        runBlocking { library.askInOrder { it.deleteEntry(id) } }
        click("Save")
        click("Save as a new entry")
        compose.waitUntil(5000) {
            runBlocking { library.ask { core ->
                core.entries(parent).singleOrNull()?.let { it.id != id && core.markdown(it.id).contains("Mine") } == true
            } }
        }
        val dir = compose.activity.noBackupFilesDir
        compose.waitUntil(5000) { !File(dir, "draft-entry-$id").exists() }
        compose.onNodeWithContentDescription("Add").performClick()
        click("New entry")
        waitFor("Markdown")
        compose.onAllNodes(hasSetTextAction())[1].performTextInput("Not saved")
        val file = File(dir, "draft-new-$parent")
        compose.waitUntil(5000) { file.exists() }
        click("Cancel")
        click("Discard changes")
        compose.waitUntil(5000) { !file.exists() }
    }

    @Test fun readerFontIsRemembered() {
        val prefs = compose.activity.getSharedPreferences("reader", 0)
        val savedFont = prefs.getString("font", null)
        val savedWeight = prefs.getString("weight", null)
        val before = ReaderStyle.from(prefs.all).family
        assumeTrue(ReaderFont.available.size > 1)
        val after = ReaderFont.available.first { it != before }
        try {
            open(Opening.Place.Chapter(chapter(0), null))
            compose.onNode(hasScrollToIndexAction()).performTouchInput { swipe(center, center - Offset(0f, 900f), 1000) }
            rest()
            val anchor = place()!!
            compose.waitUntil(5000) { compose.onAllNodes(hasContentDescription("Reader options")).fetchSemanticsNodes().isNotEmpty() }
            compose.onNodeWithContentDescription("Reader options").performClick()
            compose.onNodeWithText("Reading style").performClick()
            compose.onNodeWithText(before.name).performClick()
            compose.onNodeWithText(after.name).performClick()
            compose.waitForIdle()
            assertEquals(savedFont, prefs.getString("font", null))
            compose.onNodeWithText("Done").performClick()
            assertEquals(after.name, prefs.getString("font", null))
            rest()
            leave()
            assertEquals(anchor, place())
        } finally {
            prefs.edit().putString("font", savedFont).putString("weight", savedWeight).apply()
        }
    }

    @Test fun movesOrderingFilesAndDeletionUseTheLibrarySnapshot() = runBlocking {
        library.askInOrder { core ->
            val original = FolderProperties("First", "folder.fill", true)
            val first = core.addFolder(original, null, null)
            val second = core.addFolder(original.copy(name = "Second"), null, first)
            assertTrue(destinations(core.folders(), first).isEmpty())
            core.moveFolder(second, null)
            core.moveFolder(book, second)
            assertEquals(second, core.folder(book).parent)
            core.changeFolder(first, original, original.copy(name = "Changed", continuousPlayback = false), null)
            assertTrue(!core.folder(first).continuousPlayback)
            val before = core.folder(first).members
            val id = Draft("", text = "Body", title = " Title ").asNew().save(core, first, null, null)!!
            assertEquals("Title", core.entry(id).title)
            val file = File(folder.parentFile, "import-$first.txt")
            file.writeText("Another")
            val imported = try { core.addTextFile(first, file.path, "File.txt") } finally { file.delete() }
            assertEquals("File", core.entry(imported).title)
            core.orderEntries(first, reordered(core.entries(first), 1, -1))
            assertEquals(listOf(imported, id), core.entries(first).map { it.id })
            try {
                core.deleteFolder(first, before)
                throw AssertionError("Deleted without consent")
            } catch (_: uniffi.koro.LibraryException.ContentsChanged) {}
            core.moveEntry(id, second)
            val note = core.addNote(NewNote(id, core.entry(id).text, 0u, 2u, "Mine"))
            val section = core.notes(NotesScope.All).single()
            assertEquals(id, section.opening(section.notes.single())?.id)
            assertEquals(note, section.notes.single().id)
            core.deleteEntry(id)
            assertTrue(core.notes(NotesScope.All).isEmpty())
            core.deleteFolder(first, core.folder(first).members)
            core.deleteFolder(second, core.folder(second).members)
            assertTrue(core.folders().isEmpty())
        }
    }

    private fun chapter(index: Int) = runBlocking { library.ask { it.entries(book)[index].id } }

    /** What is stored, after the changes that were asked for. */
    private fun place(): ReadingPlace? {
        compose.waitForIdle()
        return runBlocking { library.askInOrderWithPlayer { it.folder(book).readingPlace } }
    }

    private fun open(place: Opening.Place) {
        compose.runOnIdle { opening = Opening(book, isBook = true, place) }
        compose.waitUntil(5000) { compose.onAllNodes(hasScrollToIndexAction()).fetchSemanticsNodes().isNotEmpty() }
        compose.waitForIdle()
    }

    private fun leave() {
        compose.runOnIdle { opening = null }
        compose.waitForIdle()
    }

    /** An emulator that has just started takes its time. */
    private fun waitFor(text: String) =
        compose.waitUntil(15_000) { compose.onAllNodes(hasText(text, substring = true)).fetchSemanticsNodes().isNotEmpty() }

    /** Longer than the reader waits before it saves. */
    private fun rest() {
        compose.mainClock.advanceTimeBy(1000)
        Thread.sleep(600)
        compose.waitForIdle()
    }

    /** However long the reason is, and however small the screen. */
    @Test fun aTextThatCannotBeReadCanBeTriedAgain() {
        unreadable = "The disk does not answer. ".repeat(200)
        compose.runOnIdle { opening = Opening(book, isBook = true) }
        waitFor("This cannot be opened")
        unreadable = null
        compose.onNodeWithText("Try again").performScrollTo().performClick()
        waitFor("MIDDLE")
    }

    @Test fun aLinkIntoAParagraphSavesNothing() {
        open(Opening.Place.Chapter(chapter(0), null))
        compose.onNodeWithText("MIDDLE").performTouchInput { click(centerLeft + Offset(10f, 0f)) }
        waitFor("Back to where you were")
        rest()
        // The words before the target are above the screen, so its paragraph begins there.
        val top = compose.onNodeWithText("TARGET", substring = true).fetchSemanticsNode().positionInRoot.y
        assertTrue("$top", top < 0)
        leave()
        assertNull(place())
    }

    /** How far down the list a text is, as a share of its height once the player bar is there. */
    private fun height(text: String): Float {
        compose.waitUntil(5000) { compose.onAllNodes(hasContentDescription("Play")).fetchSemanticsNodes().isNotEmpty() }
        val list = compose.onNode(hasScrollToIndexAction()).fetchSemanticsNode().boundsInRoot
        val node = compose.onNodeWithText(text, substring = true).fetchSemanticsNode()
        return (node.positionInRoot.y - list.top) / list.height
    }

    /** What was read last stays in sight above it. */
    @Test fun aPlaceOpensAThirdDownTheScreen() {
        open(Opening.Place.Chapter(chapter(1), null))
        assertEquals(1 / 3f, height("SECOND"), 0.06f)
        val before = place()
        rest()
        assertEquals(before, place())
        leave()
        // Before the start there is nothing.
        open(Opening.Place.Chapter(chapter(0), null))
        assertEquals(0f, height("MIDDLE"), 0.01f)
        compose.onNodeWithText("one").assertExists()
        rest()
        leave()
        assertEquals(before, place())
    }

    /** Also a line inside a paragraph, at each opening. */
    @Test fun aPlaceStaysWhereItIsHoweverOftenItIsOpened() {
        open(Opening.Place.Chapter(chapter(1), null))
        compose.onNode(hasScrollToIndexAction()).performTouchInput { swipe(center, center - Offset(0f, 700f), 1000) }
        leave()
        val first = place()!!
        val tops = (1..3).map {
            open(Opening.Place.Saved)
            val top = compose.onAllNodes(hasText("Lorem", substring = true)).fetchSemanticsNodes().first().positionInRoot.y
            compose.onNode(hasScrollToIndexAction()).performTouchInput { swipe(center, center - Offset(0f, 300f), 1000) }
            compose.onNode(hasScrollToIndexAction()).performTouchInput { swipe(center, center + Offset(0f, 300f), 1000) }
            compose.runOnIdle { opening = null }
            top
        }
        assertEquals("$tops", 1, tops.toSet().size)
        assertEquals(first, place())
    }

    private fun resize(size: DpSize?) {
        compose.runOnIdle { area = size }
        compose.waitForIdle()
    }

    /** The bars take most of a short window, and the place is in what is left. */
    @Test fun aPlaceIsInSightInAShortWindow() {
        area = DpSize(400.dp, 330.dp)
        open(Opening.Place.Chapter(chapter(1), null))
        height("SECOND")
        fun isInSight() {
            compose.waitForIdle()
            val list = compose.onNode(hasScrollToIndexAction()).fetchSemanticsNode().boundsInRoot
            val node = compose.onNodeWithText("SECOND").fetchSemanticsNode().boundsInRoot
            assertTrue("$list $node", node.height > 20 && node.bottom <= list.bottom && node.top >= list.top)
        }
        isInSight()
        resize(null)
        resize(DpSize(400.dp, 330.dp))
        isInSight()
        rest()
        leave()
        assertNull(place())
    }

    /** The lines break elsewhere, and that alone is no reading. */
    @Test fun anotherWidthKeepsThePlace() {
        open(Opening.Place.Chapter(chapter(0), null))
        compose.onNode(hasScrollToIndexAction()).performTouchInput { swipe(center, center - Offset(0f, 900f), 1000) }
        rest()
        val before = place()!!
        for (width in listOf(250, 330, 290)) resize(DpSize(width.dp, 700.dp))
        rest()
        leave()
        assertEquals(before, place())
    }

    /** Also what was scrolled to just now, and is not told yet. */
    @Test fun aTurnRightAfterScrollingLosesNothing() {
        open(Opening.Place.Chapter(chapter(1), null))
        compose.mainClock.autoAdvance = false
        compose.onNode(hasScrollToIndexAction()).performTouchInput { swipe(center, center - Offset(0f, 900f), 1000) }
        compose.mainClock.advanceTimeBy(100)
        compose.runOnUiThread { area = DpSize(300.dp, 700.dp) }
        compose.mainClock.advanceTimeBy(100)
        compose.mainClock.autoAdvance = true
        rest()
        leave()
        assertTrue("${place()}", place()!!.offset > 300u)
    }

    /** It gets another height once it is read, and what is below it moves. */
    @Test fun aPictureThatComesLaterIsNoReading() {
        open(Opening.Place.Link(chapter(5), "BEFORE\n".length))
        rest()
        rest()
        assertEquals(1 / 3f, height("AFTER"), 0.06f)
        leave()
        assertNull(place())
    }

    @Test fun leavingKeepsTheLine() {
        val entries = library.entryRevision
        open(Opening.Place.Chapter(chapter(0), null))
        compose.onNode(hasScrollToIndexAction()).performTouchInput { swipe(center, center - Offset(0f, 500f), 1000) }
        leave()
        val first = place()!!
        // The lists of entries need not be read again for it.
        assertEquals(entries, library.entryRevision)
        assertTrue("$first", first.offset > "MIDDLE\n".length.toUInt())
        // Opened again there, and left without reading.
        open(Opening.Place.Saved)
        rest()
        leave()
        assertEquals(first, place())
    }

    /** There is no audio yet, so it says that, and the text can be moved all the same. */
    @Test fun aTappedWordIsWhereItWaits() {
        open(Opening.Place.Chapter(chapter(1), null))
        compose.onNodeWithText("SECOND").performTouchInput { click(centerLeft + Offset(10f, 0f)) }
        waitFor("The voice is not on this device yet")
        compose.onNodeWithContentDescription("Pause").performClick()
        compose.waitUntil(5000) { compose.onAllNodes(hasContentDescription("Play")).fetchSemanticsNodes().isNotEmpty() }
        assertEquals(ReadingPlace(chapter(1), 0u), place())
        compose.onNodeWithContentDescription("Chapter progress").performTouchInput { click(center) }
        compose.waitUntil(5000) { place()!!.offset > 1000u }
        assertEquals(chapter(1), place()!!.entry)
    }

    /** Nothing plays, and the core sends the text there. */
    @Test fun theSliderOfATextWithoutAudioMovesTheText() {
        open(Opening.Place.Chapter(chapter(1), null))
        compose.onNodeWithText("SECOND").assertExists()
        compose.onNodeWithContentDescription("Chapter progress").performTouchInput { click(center) }
        compose.waitUntil(5000) { (place()?.offset ?: 0u) > 1000u }
        assertEquals(chapter(1), place()!!.entry)
        compose.waitUntil(5000) { compose.onAllNodes(hasText("SECOND")).fetchSemanticsNodes().isEmpty() }
        compose.onNodeWithContentDescription("Play").assertExists()
    }

    @Test fun anEmptyChapterOpensTheNextOne() {
        open(Opening.Place.Chapter(chapter(2), null))
        compose.onNodeWithText("FOUR").assertExists()
        compose.onNodeWithContentDescription("Reader options").performClick()
        compose.onNodeWithText("Contents").performClick()
        waitFor("one")
    }

    private fun note(chapter: String, start: Int, end: Int) = runBlocking {
        library.ask { it.addNote(NewNote(chapter, it.entry(chapter).text, start.toUInt(), end.toUInt(), "")) }
    }

    private fun notes() = runBlocking { library.askInOrder { it.notes(NotesScope.Book(book)) }.flatMap { it.notes } }

    @Test fun theNotesOfTheBookAreListedAndLeadToTheirPlaces() {
        note(chapter(1), 0, 6)
        note(chapter(0), 0, 6)
        open(Opening.Place.Chapter(chapter(3), null))
        compose.onNodeWithContentDescription("Notes").performClick()
        waitFor("Copy all")
        // Those of the first chapter come first, though they were made later.
        fun top(text: String) = compose.onNodeWithText(text).fetchSemanticsNode().positionInRoot.y
        assertTrue(top("one") < top("MIDDLE") && top("MIDDLE") < top("two") && top("two") < top("SECOND"))
        compose.onNodeWithText("SECOND").performClick()
        compose.waitUntil(5000) { compose.onAllNodes(hasText("Copy all")).fetchSemanticsNodes().isEmpty() }
        compose.onNodeWithText("SECOND").assertExists()
        assertEquals(ReadingPlace(chapter(1), 0u), place())
    }

    @Test fun aChapterOnItsOwnHasTheNotesOfTheBook() {
        note(chapter(0), 0, 6)
        note(chapter(4), 0, 3)
        compose.runOnIdle { opening = Opening(chapter(4), isBook = false) }
        waitFor("AUX")
        compose.onNodeWithContentDescription("Notes").performClick()
        waitFor("MIDDLE")
        compose.onNodeWithText("MIDDLE").performClick()
        compose.waitUntil(5000) { opening?.isBook == true }
        waitFor("Lorem")
        assertEquals(ReadingPlace(chapter(0), 0u), place())
    }

    @Test fun tooMuchToCopyIsSaid() {
        runBlocking {
            library.ask {
                val id = it.addEntry(it.addFolder(FolderProperties("Folder", "folder.fill", true), null, null), "Long", "word ".repeat(300_000))
                it.addNote(NewNote(id, it.entry(id).text, 0u, 1_400_000u, ""))
                it.addNote(NewNote(id, it.entry(id).text, 0u, 1_400_000u, ""))
                entry = id
            }
        }
        compose.runOnIdle { opening = Opening(entry, isBook = false) }
        waitFor("word")
        compose.onNodeWithContentDescription("Notes").performClick()
        waitFor("Copy all")
        compose.onNodeWithText("Copy all").performClick()
        compose.waitUntil(5000) { library.problem != null }
        assertEquals("This is too much text to copy at once.", library.problem)
    }

    /** How wide the line under a paragraph is, in pixels. */
    private fun underlined(text: String): Int {
        val image = compose.onNodeWithText(text, substring = true).captureToImage().toPixelMap()
        return (0..<image.width).count { x -> (0..<image.height).any { y -> image[x, y] == koroAccent } }
    }

    @Test fun theWordsOfANoteAreUnderlined() {
        open(Opening.Place.Chapter(chapter(1), null))
        assertEquals(0, underlined("SECOND"))
        val all = note(chapter(1), 0, 6)
        compose.waitUntil(5000) { underlined("SECOND") > 0 }
        val width = underlined("SECOND")
        runBlocking { library.ask { it.deleteNote(all) } }
        compose.waitUntil(5000) { underlined("SECOND") == 0 }
        note(chapter(1), 0, 3)
        compose.waitUntil(5000) { underlined("SECOND") > 0 }
        assertTrue(underlined("SECOND") < width * 2 / 3)
    }

    @Test fun aCommentOutlivesItsNote() {
        val id = note(chapter(0), 0, 6)
        open(Opening.Place.Chapter(chapter(3), null))
        compose.onNodeWithContentDescription("Notes").performClick()
        waitFor("Copy all")
        compose.onNodeWithContentDescription("More").performClick()
        compose.onNodeWithText("Add a comment").performClick()
        compose.onNode(hasSetTextAction()).performTextInput("Mine")
        runBlocking { library.ask { it.deleteNote(id) } }
        waitFor("This note was deleted")
        compose.onNode(hasSetTextAction()).assertTextContains("Mine")
        compose.onNodeWithText("Copy the comment and close").assertExists()
        compose.onNodeWithText("Cancel").performClick()
        compose.onNodeWithText("Discard changes").performClick()
        waitFor("There are no notes yet")
        assertTrue(compose.onAllNodes(hasSetTextAction()).fetchSemanticsNodes().isEmpty())
    }

    @Test fun aNoteGetsACommentAndIsDeleted() {
        note(chapter(0), 0, 6)
        open(Opening.Place.Chapter(chapter(3), null))
        compose.onNodeWithContentDescription("Notes").performClick()
        waitFor("Copy all")
        compose.onNodeWithContentDescription("More").performClick()
        compose.onNodeWithText("Add a comment").performClick()
        compose.onNode(hasSetTextAction()).performTextInput("Mine")
        // What was written is not lost by accident.
        compose.onNodeWithText("Cancel").performClick()
        compose.onNodeWithText("Keep editing").performClick()
        // Meanwhile it is changed elsewhere.
        val id = notes().single().id
        runBlocking { library.ask { it.setComment(id, TextChange("", "Theirs")) } }
        waitFor("Theirs")
        compose.onNodeWithText("Save").performClick()
        waitFor("Replace it with mine")
        assertEquals("Theirs", notes().single().comment)
        compose.onNodeWithText("Replace it with mine").performClick()
        compose.waitUntil(5000) { notes().single().comment == "Mine" }
        compose.waitUntil(5000) { compose.onAllNodes(hasText("Save")).fetchSemanticsNodes().isEmpty() }
        // The list is read again after the change.
        waitFor("Mine")

        compose.onNodeWithContentDescription("More").performClick()
        compose.onNodeWithText("Delete").performClick()
        waitFor("There are no notes yet")
        assertEquals(emptyList<Any>(), notes())
    }

    @Test fun aScreenReaderGetsALongListOfLinks() {
        open(Opening.Place.Chapter(chapter(3), null))
        val automation = InstrumentationRegistry.getInstrumentation().uiAutomation
        fun find(node: AccessibilityNodeInfo?): Pair<AccessibilityNodeInfo, Int>? {
            if (node == null) return null
            node.actionList.find { it.label == "Show 40 links" }?.let { return node to it.id }
            return (0..<node.childCount).firstNotNullOfOrNull { find(node.getChild(it)) }
        }
        var found: Pair<AccessibilityNodeInfo, Int>? = null
        // The tree is built once a service asks for it.
        compose.waitUntil(5000) { find(automation.rootInActiveWindow).also { found = it } != null }
        found!!.let { (node, action) -> node.performAction(action) }
        waitFor("here (2)")
        compose.onNodeWithText("here (2)").performClick()
        // Its own target, and not that of the first link of this name.
        waitFor("SECOND")
        waitFor("Back to where you were")
    }
}

/** An EPUB of chapters, each a name and its body. */
private fun writeBook(file: File, vararg chapters: Pair<String, String>) {
    val names = chapters.map { it.first }
    ZipOutputStream(file.outputStream()).use { zip ->
        fun add(name: String, content: String) {
            zip.putNextEntry(ZipEntry(name))
            zip.write(content.toByteArray())
        }
        fun page(body: String) = "<html xmlns=\"http://www.w3.org/1999/xhtml\" xmlns:epub=\"http://www.idpf.org/2007/ops\"><body>$body</body></html>"
        add("mimetype", "application/epub+zip")
        add("META-INF/container.xml", """<container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container"><rootfiles><rootfile full-path="c.opf" media-type="application/oebps-package+xml"/></rootfiles></container>""")
        add("c.opf", """<package xmlns="http://www.idpf.org/2007/opf" version="3.0" unique-identifier="i"><metadata xmlns:dc="http://purl.org/dc/elements/1.1/"><dc:identifier id="i">test</dc:identifier><dc:title>Test</dc:title><dc:language>en</dc:language></metadata><manifest><item id="nav" href="nav.xhtml" media-type="application/xhtml+xml" properties="nav"/><item id="tall" href="tall.png" media-type="image/png"/>${names.joinToString("") { "<item id=\"$it\" href=\"$it.xhtml\" media-type=\"application/xhtml+xml\"/>" }}</manifest><spine>${names.joinToString("") { "<itemref idref=\"$it\"${if (it == "aux") " linear=\"no\"" else ""}/>" }}</spine></package>""")
        add("nav.xhtml", page("<nav epub:type=\"toc\"><ol>${names.joinToString("") { "<li><a href=\"$it.xhtml\">$it</a></li>" }}</ol></nav>"))
        val picture = Bitmap.createBitmap(700, 1000, Bitmap.Config.ARGB_8888)
        zip.putNextEntry(ZipEntry("tall.png"))
        picture.compress(Bitmap.CompressFormat.PNG, 100, zip)
        for ((name, body) in chapters) add("$name.xhtml", page(body))
    }
}
