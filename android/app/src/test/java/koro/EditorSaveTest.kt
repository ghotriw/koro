package koro

import java.io.File
import java.io.IOException
import java.util.concurrent.TimeUnit
import kotlin.io.path.createTempDirectory
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.test.StandardTestDispatcher
import kotlinx.coroutines.test.runCurrent
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import uniffi.koro.KoroLibraryInterface
import uniffi.koro.LibraryException
import uniffi.koro.RecordingFormat
import uniffi.koro.TextChange

@OptIn(ExperimentalCoroutinesApi::class)
class EditorSaveTest {
    @Test fun editingOnlyTheTextKeepsTheImportedTitle() {
        val core = object : KoroLibraryInterface by FakeCore() {
            override fun editEntry(id: String, title: TextChange?, markdown: TextChange?, agreed: String?) {
                assertNull(title)
                assertEquals(TextChange("Old", "New"), markdown)
            }
        }
        Draft("Old", " File ", "New").save(core, "folder", "id", null)
        assertEquals("Mine\n\nOld", Draft("Old", " File ", title = "Mine").copied)
    }

    @Test fun consentForTheFirstFileDoesNotDismissTheSecondQuestion() = runTest {
        val dir = createTempDirectory().toFile()
        try {
            var current = "first"
            val core = object : KoroLibraryInterface by FakeCore() {
                override fun editEntry(id: String, title: TextChange?, markdown: TextChange?, agreed: String?) {
                    if (agreed != current) throw LibraryException.RecordingWouldBeLost(current)
                }
            }
            val source = object : LibrarySource {
                override fun open() = Core(core, FakePlayer())
                override fun startOver() = open()
            }
            val dispatcher = StandardTestDispatcher(testScheduler)
            val model = LibraryModel(source, FakeSound(), FakeSettings(), backgroundScope, dispatcher)
            model.open()
            val file = DraftFile(File(dir, "draft"))
            val writing = Writing(file, model, backgroundScope, dispatcher)
            val draft = Draft("Original", "Title", "New text")
            writing.start { draft }
            runCurrent()
            writing.update(draft)
            val editor = model.editor("session")
            fun save(hash: String?) {
                editor.entry(writing, draft, "folder", "entry", hash) { error("copy") }
                runCurrent()
            }
            save(null)
            val first = (editor.conflict as LibraryException.RecordingWouldBeLost).recording
            current = "second"
            save(first)
            assertFalse(editor.done)
            assertEquals(draft, file.read())
            val second = (editor.conflict as LibraryException.RecordingWouldBeLost).recording
            assertEquals(current, second)
            save(second)
            assertTrue(editor.done)
            assertNull(file.read())
        } finally { dir.deleteRecursively() }
    }

    @Test fun theNewScreenSeesTheSameSaveAndTheRecordingGoesToItsOnlyEntry() {
        val dir = createTempDirectory().toFile()
        try { save(dir, "normal") } finally { dir.deleteRecursively() }
    }

    @Test fun aMissingRecordingLeavesTheTextOnDiskAndOffersAnotherSave() = runTest {
        val dir = createTempDirectory().toFile()
        try {
            val dispatcher = StandardTestDispatcher(testScheduler)
            val model = library(FakeCore(), backgroundScope, dispatcher)
            val file = DraftFile(File(dir, "draft"))
            val writing = Writing(file, model, backgroundScope, dispatcher)
            writing.start { Draft("") }
            runCurrent()
            val draft = Draft("", text = "Keep me", title = "Story", recording = "missing").asNew()
            writing.update(draft)
            val save = model.editor("new")
            save.entry(writing, draft, "folder", null, null, { throw IOException("No access") }) { error("copy") }
            runCurrent()
            assertFalse(save.busy || save.done)
            assertEquals("No access", model.problem)
            assertEquals(draft, file.read())
            writing.stop()
        } finally { dir.deleteRecursively() }
    }

    @Test fun aCleanupFailureDoesNotRetryOrStopTheRecording() {
        val dir = createTempDirectory().toFile()
        try { save(dir, "cleanup") } finally { dir.deleteRecursively() }
    }

    @Test fun endingTheProcessDuringCopyLeavesNoDraft() = child("copy")
    @Test fun endingTheProcessAtCommitRecoversById() = child("commit")

    private fun child(at: String) {
        val dir = createTempDirectory().toFile()
        try {
            val path = System.getProperty("java.class.path")
            val child = ProcessBuilder(File(System.getProperty("java.home"), "bin/java").path,
                "-cp", path, javaClass.name, dir.path, at).redirectErrorStream(true).redirectOutput(File(dir, "log")).start()
            try {
                assertTrue(child.waitFor(30, TimeUnit.SECONDS))
                assertEquals(File(dir, "log").readText(), 42, child.exitValue())
                if (at == "commit") {
                    val committed = File(dir, "committed").readText()
                    val file = DraftFile(File(dir, "draft"))
                    assertEquals(committed, file.read()!!.newId)
                    runTest {
                        val dispatcher = StandardTestDispatcher(testScheduler)
                        val core = FakeCore().apply { entries = listOf(chapter(committed)) }
                        val model = library(core, backgroundScope, dispatcher)
                        model.open()
                        val restored = Writing(file, model, backgroundScope, dispatcher)
                        restored.start(newEntry = true) { Draft("").asNew() }
                        runCurrent()
                        assertEquals("", restored.value!!.text)
                        assertTrue(restored.value!!.newId != committed)
                        restored.stop()
                    }
                } else assertEquals("sound", File(dir, "audio").readText())
                assertNull(DraftFile(File(dir, "draft")).read())
            } finally { if (child.isAlive) child.destroyForcibly() }
        } finally { dir.deleteRecursively() }
    }

    companion object {
        @JvmStatic fun main(args: Array<String>) = save(File(args[0]), args[1])

        private fun save(dir: File, mode: String) = runTest {
            val dispatcher = StandardTestDispatcher(testScheduler)
            val work = FakeWork()
            val file = File(dir, "draft")
            val draft = Draft("", title = "Title", text = "Text", recording = "recording").asNew()
            lateinit var model: LibraryModel
            lateinit var writing: Writing
            var count = 0
            val core = object : KoroLibraryInterface by FakeCore() {
                override fun addEntryWithId(folder: String, title: String, markdown: String, id: String): String {
                    assertEquals(draft.newId, id)
                    assertEquals(draft, DraftFile(file).read())
                    File(dir, "committed").writeText(requireNotNull(id))
                    if (mode == "commit") Runtime.getRuntime().halt(42)
                    count++
                    // The original composition ends while addEntry is still on the stack.
                    writing.stop()
                    val restored = model.editor("session")
                    assertTrue(restored.busy)
                    restored.entry(writing, draft, folder, null, null) { error("second copy") }
                    return id
                }
            }
            val source = object : LibrarySource {
                override fun open() = Core(core, FakePlayer(), work)
                override fun startOver() = open()
            }
            model = LibraryModel(source, FakeSound(), FakeSettings(), backgroundScope, dispatcher)
            model.open()
            val storage = if (mode == "cleanup") DraftFile(file) { throw IOException("Cannot delete") } else DraftFile(file)
            writing = Writing(storage, model, backgroundScope, dispatcher)
            writing.start { Draft("") }
            runCurrent()
            writing.update(draft)
            model.editor("session").entry(writing, draft, "folder", null, null) { id ->
                assertEquals(mode == "cleanup", file.exists())
                model.chooseRecording(id, RecordingFormat(1.0, 64000u, false), emptyList(), File(dir, "audio"), fromDraft = true) {
                    it.writeText("sound")
                    if (mode == "copy") Runtime.getRuntime().halt(42)
                    "sound.m4a"
                }
            }
            runCurrent()
            model.editor("session").entry(writing, draft, "folder", null, null) { error("duplicate") }
            runCurrent()
            assertEquals(1, count)
            assertTrue(model.editor("session").done)
            assertEquals(listOf(listOf(draft.newId, "sound", "sound.m4a")), work.chosen)
            assertEquals(listOf(listOf(draft.newId) to emptyList<String>()), work.aligned)
            assertEquals(mode == "cleanup", file.exists())
            if (mode == "cleanup") assertTrue(model.problem!!.contains("Cannot delete"))
        }
    }
}
