package koro

import java.io.File
import java.io.IOException
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.test.StandardTestDispatcher
import kotlinx.coroutines.test.TestScope
import kotlinx.coroutines.test.advanceTimeBy
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import uniffi.koro.KoroModelsInterface
import uniffi.koro.ModelFile
import uniffi.koro.ModelState
import uniffi.koro.ModelsException
import uniffi.koro.Voice

/** A model of two files of ten bytes. */
private class FakeModels : KoroModelsInterface {
    val loaded = mutableSetOf<String>()
    var isInstalled = false
    var isInUse = false
    var damaged: String? = null
    var free = 0uL
    val log = mutableListOf<String>()
    override fun names() = listOf("phonon")
    override fun voices() = listOf<Voice>()
    override fun speeds(voice: String) = listOf(1.0)
    override fun engines() = if (isInstalled) listOf("phonon") else listOf()
    override fun state(name: String) =
        if (isInstalled) ModelState.Installed(20uL, false) else ModelState.Missing(loaded.size.toULong() * 10uL, 20uL)
    override fun load(name: String, free: ULong): List<ModelFile> {
        log += "load"
        this.free = free
        if (free < 20uL) throw ModelsException.NoSpace(20uL)
        return if (isInstalled) listOf() else (listOf("a", "b") - loaded).map { ModelFile(it, it, 10uL) }
    }
    override fun arrived(name: String, url: String, file: String) {
        log += "arrived $url"
        if (url in loaded) throw ModelsException.Failed("No such file")
        if (url == damaged) throw ModelsException.Damaged(url)
        loaded += url
        isInstalled = loaded.size == 2
    }
    override fun deleteModel(name: String) {
        log += "delete"
        if (isInUse) throw ModelsException.InUse()
        isInstalled = false
        loaded.clear()
    }
}

private class FakeDownloads : Downloads {
    val there = mutableMapOf<String, Download.State>()
    val started = mutableListOf<String>()
    var failure: IOException? = null
    val forgotten = mutableSetOf<String>()
    override fun all(): List<Download> {
        failure?.let { throw it }
        looks -= 1
        if (looks == 0) throw IOException("It ended")
        there -= forgotten
        forgotten.clear()
        return there.map { Download(it.key.hashCode().toLong(), "phonon", it.key, it.value) }
    }
    override fun start(model: String, url: String) {
        failure?.let { throw it }
        started += url
        there[url] = Download.State.Running(0uL, false)
    }
    /** It ends after so many looks, and is on again after one more. */
    var looks = Int.MAX_VALUE
    override fun remove(id: Long) { there.keys.removeIf { it.hashCode().toLong() == id } }
    override fun forget(model: String) { forgotten += there.keys }
    fun comes(url: String) { there[url] = Download.State.Here(File(url)) }
}

@OptIn(ExperimentalCoroutinesApi::class)
class ModelsModelTest {
    private val core = FakeModels()
    private val downloads = FakeDownloads()
    private var free = 100uL
    private var engines: List<String>? = null

    private fun TestScope.model(): ModelsModel {
        val dispatcher = StandardTestDispatcher(testScheduler)
        return ModelsModel(downloads, { free }, backgroundScope, dispatcher, { engines = it }) { core }
    }

    /** It is loading, and has looked at least once more. */
    private fun TestScope.goOn() = advanceTimeBy(1500)

    /** Not until nothing is left to do: a download that nobody ends is looked at for ever. */
    private fun TestScope.settle() = advanceTimeBy(60_000)

    private val installed = ModelsModel.Status.Installed(20uL, false)

    @Test fun aModelIsLoadedAndTheEnginesAreTold() = runTest {
        val model = model()
        settle()
        assertEquals(ModelsModel.Status.Missing(20uL), model.statuses["phonon"])
        model.load("phonon")
        model.load("phonon")
        goOn()
        downloads.there["a"] = Download.State.Running(4uL, false)
        downloads.there["b"] = Download.State.Running(0uL, true)
        goOn()
        val loading = model.statuses["phonon"] as ModelsModel.Status.Loading
        assertEquals(listOf(4uL, 20uL, true), listOf(loading.loaded, loading.size, loading.waits))
        downloads.comes("a")
        goOn()
        assertEquals(10uL, (model.statuses["phonon"] as ModelsModel.Status.Loading).loaded)
        assertNull(engines)
        downloads.comes("b")
        settle()
        assertEquals(installed, model.statuses["phonon"])
        assertEquals(listOf("phonon"), engines)
        assertEquals(listOf("a", "b"), downloads.started)
        assertTrue(downloads.there.isEmpty())
    }

    @Test fun aDamagedFileFailsAndOnlyItIsLoadedAgain() = runTest {
        core.damaged = "b"
        val model = model()
        model.load("phonon")
        goOn()
        downloads.comes("b")
        downloads.comes("a")
        settle()
        assertTrue(model.statuses["phonon"] is ModelsModel.Status.Failed)
        assertTrue(downloads.there.isEmpty())
        core.damaged = null
        model.load("phonon")
        goOn()
        downloads.comes("b")
        settle()
        assertEquals(installed, model.statuses["phonon"])
        assertEquals(listOf("a", "b", "b"), downloads.started)
    }

    @Test fun aFailureEndsTheOthersAndCanBeTriedAgain() = runTest {
        val model = model()
        model.load("phonon")
        goOn()
        downloads.there["a"] = Download.State.Failed("The server answered 503.")
        settle()
        assertEquals(ModelsModel.Status.Failed("The server answered 503."), model.statuses["phonon"])
        assertTrue(downloads.there.isEmpty())
        model.load("phonon")
        goOn()
        for (url in listOf("a", "b")) downloads.comes(url)
        settle()
        assertEquals(installed, model.statuses["phonon"])
    }

    @Test fun cancelKeepsTheWholeFiles() = runTest {
        val model = model()
        model.load("phonon")
        goOn()
        // It has come, and nobody has looked yet.
        downloads.comes("a")
        model.cancel("phonon")
        settle()
        assertEquals(ModelsModel.Status.Cancelled(10uL, 20uL), model.statuses["phonon"])
        assertTrue(downloads.there.isEmpty())
        model.load("phonon")
        goOn()
        assertEquals(listOf("a", "b", "b"), downloads.started)
    }

    @Test fun aModelThatIsWholeWhenItIsCancelledIsToldToThePlayer() = runTest {
        val model = model()
        model.load("phonon")
        goOn()
        for (url in listOf("a", "b")) downloads.comes(url)
        model.cancel("phonon")
        settle()
        assertEquals(installed, model.statuses["phonon"])
        assertEquals(listOf("phonon"), engines)
    }

    @Test fun aNewDownloadComesAfterWhatWasDoneBefore() = runTest {
        val model = model()
        model.load("phonon")
        goOn()
        core.log.clear()
        model.cancel("phonon")
        model.load("phonon")
        model.delete("phonon")
        model.load("phonon")
        goOn()
        assertEquals("load", core.log.last())
        assertEquals(setOf("a", "b"), downloads.there.keys)
        assertTrue(model.statuses["phonon"] is ModelsModel.Status.Loading)
        for (url in listOf("a", "b")) downloads.comes(url)
        settle()
        assertEquals(installed, model.statuses["phonon"])
    }

    @Test fun whoCancelsInTheNotificationCancels() = runTest {
        val model = model()
        model.load("phonon")
        goOn()
        downloads.there -= "a"
        settle()
        assertEquals(ModelsModel.Status.Missing(20uL), model.statuses["phonon"])
        assertTrue(downloads.there.isEmpty())
    }

    /** The system went on without the app. What it has loaded takes space already. */
    @Test fun aDownloadOfAnEarlierRunGoesOn() = runTest {
        downloads.comes("a")
        downloads.there["b"] = Download.State.Running(5uL, false)
        free = 15uL
        val model = model()
        goOn()
        assertEquals(20uL, core.free)
        assertTrue(model.statuses["phonon"] is ModelsModel.Status.Loading)
        downloads.comes("b")
        settle()
        assertEquals(installed, model.statuses["phonon"])
        assertEquals(listOf("phonon"), engines)
        assertTrue(downloads.started.isEmpty())
    }

    /** The app was not there to see it. The file that is whole is kept, and nothing begins until the user says so. */
    @Test fun whoCancelsInTheNotificationWithoutTheAppCancels() = runTest {
        downloads.comes("a")
        val model = model()
        settle()
        assertEquals(ModelsModel.Status.Cancelled(10uL, 20uL), model.statuses["phonon"])
        assertTrue(downloads.started.isEmpty())
        model.load("phonon")
        goOn()
        assertEquals(listOf("b"), downloads.started)
    }

    /** Whatever else of it still runs is ended, as when the app sees it. */
    @Test fun oneThatIsCancelledWithoutTheAppEndsTheOthers() = runTest {
        downloads.there["a"] = Download.State.Running(5uL, false)
        val model = model()
        settle()
        assertEquals(ModelsModel.Status.Missing(20uL), model.statuses["phonon"])
        assertTrue(downloads.there.isEmpty() && downloads.started.isEmpty())
    }

    @Test fun aFailureWithoutTheAppIsSaid() = runTest {
        downloads.comes("a")
        downloads.there["b"] = Download.State.Failed("The server answered 503.")
        val model = model()
        settle()
        assertEquals(ModelsModel.Status.Failed("The server answered 503."), model.statuses["phonon"])
        assertEquals(setOf("a"), core.loaded)
        assertTrue(downloads.there.isEmpty() && downloads.started.isEmpty())
    }

    @Test fun aDamagedFileThatCameWithoutTheAppIsSaid() = runTest {
        core.damaged = "a"
        downloads.comes("a")
        downloads.comes("b")
        val model = model()
        settle()
        assertEquals(ModelsModel.Status.Failed("A file arrived damaged. Try again."), model.statuses["phonon"])
        assertEquals(setOf("b"), core.loaded)
        core.damaged = null
        model.load("phonon")
        goOn()
        assertEquals(listOf("a"), downloads.started)
    }

    /** The app ended after the core had moved a file away, and before the system knew that. */
    @Test fun aFileThatTheCoreHasAlreadyEndsNothing() = runTest {
        core.loaded += "a"
        downloads.comes("a")
        downloads.there["b"] = Download.State.Running(5uL, false)
        val model = model()
        goOn()
        assertTrue(model.statuses["phonon"] is ModelsModel.Status.Loading)
        assertEquals(setOf("b"), downloads.there.keys)
        downloads.comes("b")
        settle()
        assertEquals(installed, model.statuses["phonon"])
    }

    /** The last files are taken while it is cleaned up after a failure. */
    @Test fun aModelThatIsWholeAfterAFailureIsToldToThePlayer() = runTest {
        val model = model()
        model.load("phonon")
        goOn()
        for (url in listOf("a", "b")) downloads.comes(url)
        downloads.looks = 1
        settle()
        assertEquals(installed, model.statuses["phonon"])
        assertEquals(listOf("phonon"), engines)
    }

    /** The system goes on with it once its downloads are turned on again, and nobody wants it any more. */
    @Test fun whatEndsWithoutTheSystemsDownloadsDoesNotComeBack() = runTest {
        for (end in listOf(ModelsModel::cancel, ModelsModel::delete)) {
            val model = model()
            model.load("phonon")
            goOn()
            assertEquals(2, downloads.there.size)
            downloads.failure = IOException("It is off")
            end(model, "phonon")
            goOn()
            downloads.failure = null
            downloads.started.clear()
            val next = model()
            settle()
            assertEquals(ModelsModel.Status.Missing(20uL), next.statuses["phonon"])
            assertTrue(downloads.there.isEmpty() && downloads.started.isEmpty())
        }
    }

    @Test fun aModelCanBeDeletedWithoutTheSystemsDownloads() = runTest {
        core.isInstalled = true
        downloads.failure = IOException("It is off")
        val model = model()
        settle()
        model.delete("phonon")
        settle()
        assertEquals(ModelsModel.Status.Missing(20uL), model.statuses["phonon"])
        assertNull(model.problem)
    }

    @Test fun aDeletedModelDoesNotComeBack() = runTest {
        downloads.there["a"] = Download.State.Running(5uL, false)
        val model = model()
        model.delete("phonon")
        settle()
        model.load("phonon")
        goOn()
        model.delete("phonon")
        settle()
        assertEquals(ModelsModel.Status.Missing(20uL), model.statuses["phonon"])
        assertTrue(downloads.there.isEmpty())
    }

    @Test fun aModelInUseStaysAndSaysWhy() = runTest {
        core.isInstalled = true
        core.isInUse = true
        val model = model()
        settle()
        model.delete("phonon")
        settle()
        assertEquals(installed, model.statuses["phonon"])
        assertEquals("Somebody listens to it. Stop the speech first.", model.problem)
    }

    @Test fun withoutSpaceNothingIsAskedFor() = runTest {
        free = 19uL
        val model = model()
        model.load("phonon")
        settle()
        assertEquals(ModelsModel.Status.Failed("1 MB of free space are needed."), model.statuses["phonon"])
        assertTrue(downloads.started.isEmpty())
    }

    @Test fun withoutTheSystemsDownloadsItSaysSoAndTheRestWorks() = runTest {
        core.isInstalled = true
        downloads.failure = IOException("It is off")
        val model = model()
        settle()
        assertEquals(installed, model.statuses["phonon"])
        core.isInstalled = false
        model.load("phonon")
        settle()
        assertEquals(ModelsModel.Status.Failed("It is off"), model.statuses["phonon"])
    }
}
