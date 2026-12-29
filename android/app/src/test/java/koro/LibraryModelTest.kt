package koro

import java.io.IOException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.Job
import kotlinx.coroutines.launch
import kotlinx.coroutines.test.StandardTestDispatcher
import kotlinx.coroutines.test.advanceUntilIdle
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

@OptIn(ExperimentalCoroutinesApi::class)
class LibraryModelTest {
    private val core = FakeCore()

    @Test fun foldersAreReadByOneCallAtATime() = runTest {
        val held = Held()
        library(core, CoroutineScope(StandardTestDispatcher(testScheduler)), held).open()
        testScheduler.runCurrent()
        held.waiting.removeFirst().run()
        testScheduler.runCurrent()
        // The first reading waits, and an older answer must not come after a newer one.
        repeat(3) { core.changed(changes(folders = setOf("a"))) }
        testScheduler.runCurrent()
        // One is the first event of the player.
        assertEquals(2, held.waiting.size)
        while (held.waiting.isNotEmpty()) {
            held.waiting.removeFirst().run()
            testScheduler.runCurrent()
        }
        assertEquals(2, core.folderReads)
    }

    @Test fun aSavedPlaceReadsNoEntriesAgain() = runTest {
        val library = library(core, CoroutineScope(StandardTestDispatcher(testScheduler)), StandardTestDispatcher(testScheduler))
        library.open()
        advanceUntilIdle()
        // As the core says it: the place of a book is in its folder too.
        core.changed(changes(folders = setOf("book"), places = setOf("a")))
        advanceUntilIdle()
        assertEquals(listOf(1, 0, 2), listOf(library.revision, library.entryRevision, core.folderReads))
        core.changed(changes(entries = setOf("a")))
        advanceUntilIdle()
        assertEquals(1, library.entryRevision)
    }

    @Test fun waitingForACloudFileDoesNotBlockChangesAndABadFileDoesNotStopTheBatch() = runTest {
        val dir = kotlin.io.path.createTempDirectory().toFile()
        val library = library(core, backgroundScope, kotlinx.coroutines.Dispatchers.IO)
        library.open()
        val entered = kotlinx.coroutines.CompletableDeferred<Unit>()
        val resume = java.util.concurrent.CountDownLatch(1)
        val changed = kotlinx.coroutines.CompletableDeferred<Unit>()
        try {
            val job = library.importTexts("folder", dir, listOf(
                TextDocument("first", { "First.md" }) {
                    entered.complete(Unit)
                    check(resume.await(10, java.util.concurrent.TimeUnit.SECONDS))
                },
                TextDocument("bad", { "Broken.txt" }) { throw IOException("Offline") },
                TextDocument("last", { "Last.txt" }) {},
            ))
            entered.await()
            library.change { changed.complete(Unit) }
            changed.await()
            assertEquals(emptyList<String>(), core.imported)
            resume.countDown()
            job.join()
            assertEquals(listOf("First.md", "Last.txt"), core.imported)
            assertEquals("Broken.txt: Offline", library.problem)
            assertEquals(0, dir.listFiles()!!.size)
        } finally {
            resume.countDown()
            dir.deleteRecursively()
        }
    }

    @Test fun changesKeepTheirOrder() = runTest {
        val library = library(core, CoroutineScope(StandardTestDispatcher(testScheduler)), StandardTestDispatcher(testScheduler))
        val done = mutableListOf<Int>()
        // Also those that are asked for before the library is open.
        repeat(3) { number -> library.change { done += number } }
        library.open()
        repeat(3) { number -> library.change { done += number + 3 } }
        assertEquals((0..5).toList(), library.askInOrder { done.toList() })
    }

    @Test fun anErrorOfAnOlderQuestionIsNotSaid() = runTest {
        val main = CoroutineScope(StandardTestDispatcher(testScheduler))
        val library = library(core, main, StandardTestDispatcher(testScheduler))
        library.open()
        lateinit var older: Job
        older = main.launch {
            library.attempt {
                library.ask {
                    // The core goes on, whatever happens to the question.
                    older.cancel()
                    throw IOException("Older")
                }
            }
        }
        advanceUntilIdle()
        assertNull(library.problem)
        main.launch { library.attempt { library.ask { throw IOException("Broken") } } }
        advanceUntilIdle()
        assertEquals("Broken", library.problem)
    }

    @Test fun placesAloneAreReadOnlyForAListOnTheScreen() = runTest {
        val library = library(core, CoroutineScope(StandardTestDispatcher(testScheduler)), StandardTestDispatcher(testScheduler))
        library.open()
        advanceUntilIdle()
        core.changed(changes(folderPlaces = setOf("book")))
        advanceUntilIdle()
        assertEquals(listOf(1, 1), listOf(library.revision, core.folderReads))
        library.showsList(true)
        advanceUntilIdle()
        assertEquals(2, core.folderReads)
        core.changed(changes(folderPlaces = setOf("book")))
        advanceUntilIdle()
        assertEquals(3, core.folderReads)
    }
}
