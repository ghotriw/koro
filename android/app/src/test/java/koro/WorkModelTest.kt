package koro

import java.io.File
import java.io.IOException
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.test.StandardTestDispatcher
import kotlinx.coroutines.test.TestScope
import kotlinx.coroutines.test.advanceTimeBy
import kotlinx.coroutines.test.advanceUntilIdle
import kotlinx.coroutines.test.runCurrent
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test
import uniffi.koro.AgreedAudio
import uniffi.koro.BookAudio
import uniffi.koro.Changes
import uniffi.koro.EntryAudio
import uniffi.koro.JobToDo
import uniffi.koro.KoroWorkInterface
import uniffi.koro.LibraryException
import uniffi.koro.PlayerAnswer
import uniffi.koro.PlayerEvent
import uniffi.koro.PlayerState
import uniffi.koro.RecordingFormat
import uniffi.koro.Speech
import uniffi.koro.WaitingFor
import uniffi.koro.WorkToDo
import uniffi.koro.WorkTools

/** Work that does what the test says at each call, and answers whether to call again. */
class FakeWork : KoroWorkInterface {
    val calls = ArrayDeque<(WorkTools) -> Boolean>()
    var called = 0
    var unloaded = 0
    override fun work(tools: WorkTools): Boolean { called += 1; return calls.removeFirstOrNull()?.invoke(tools) ?: false }
    val paused = mutableListOf<Boolean>()
    override fun setPaused(isPaused: Boolean) { paused += isPaused }
    var jobs = listOf<String>()
    var listens = false
    var isBroken = false
    var name = "Chapter"
    override fun toDo() = if (isBroken) throw LibraryException.Failed("Broken") else WorkToDo(jobs.map { JobToDo(it, "$name $it") }, listens)
    override fun unloadModel(): Boolean { unloaded += 1; return true }
    override fun bookAudio(book: String, app: Speech): BookAudio = error("not expected")
    override fun entryAudio(entry: String, app: Speech): EntryAudio = error("not expected")
    val cancelled = mutableListOf<List<String>>()
    override fun generate(entries: List<String>, app: Speech): UInt = error("not expected")
    override fun generateAgain(entry: String, speech: Speech, agreed: String?) = error("not expected")
    override fun chooseFile(entry: String, file: String, name: String, format: RecordingFormat, free: ULong?) {
        chosen += listOf(entry, File(file).readText(), name)
    }
    val chosen = mutableListOf<List<String>>()
    val listened = mutableListOf<String>()
    override fun alignToListen(entry: String) { listened += entry }
    override fun forgetFile(entry: String) = error("not expected")
    override fun align(entries: List<String>, agreed: List<String>): UInt { aligned += entries to agreed; return 1u }
    val aligned = mutableListOf<Pair<List<String>, List<String>>>()
    val removed = mutableListOf<Pair<List<AgreedAudio>, String?>>()
    override fun removeAudio(agreed: List<AgreedAudio>, playing: String?): UInt { removed += agreed to playing; return 1u }
    override fun cancel(entries: List<String>) { cancelled += entries }
    override fun retry(entry: String) = error("not expected")
}

@OptIn(ExperimentalCoroutinesApi::class)
class WorkModelTest {
    private val core = FakeWork()
    private val said = mutableListOf<String>()

    private fun TestScope.work() = WorkModel({ 7uL }, this, StandardTestDispatcher(testScheduler), said::add) { core }

    @Test fun itIsCalledUntilThereIsNothingToDo() = runTest {
        val work = work()
        core.calls += listOf({ true }, { true }, { false })
        work.wake()
        advanceUntilIdle()
        assertEquals(3, core.called)
    }

    /** The core can have looked before the job came. */
    @Test fun whatComesMeanwhileIsAskedForAfterwards() = runTest {
        val work = work()
        core.calls += { work.changed(); work.wake(); false }
        work.wake()
        advanceUntilIdle()
        assertEquals(2 to 1, core.called to work.revision)
    }

    @Test fun aFailureOfTheLibraryIsSaidAndTheNextJobIsTried() = runTest {
        val work = work()
        core.calls += { throw IOException("Broken") }
        work.wake()
        advanceUntilIdle()
        work.wake()
        advanceUntilIdle()
        assertEquals(listOf("Broken") to 2, said.toList() to core.called)
    }

    @Test fun theProgressIsShownWhileItWorks() = runTest {
        val work = work()
        core.calls += { it.progress("a", 40u); assertEquals(7uL, it.freeSpace()); true }
        core.calls += { assertEquals(WorkModel.Progress("a", 40), work.progress); false }
        work.wake()
        advanceUntilIdle()
        assertNull(work.progress)
        assertEquals(2, core.called)
    }

    @Test fun theModelGoesAWhileAfterTheWork() = runTest {
        val work = work()
        work.wake()
        advanceTimeBy(30_000)
        work.wake()
        advanceTimeBy(50_000)
        assertEquals(0, core.unloaded)
        advanceTimeBy(20_000)
        assertEquals(1, core.unloaded)
    }

    private class Lock : Awake {
        val told = mutableListOf<Boolean>()
        override fun hold() { told += true }
        override fun letGo() { told += false }
    }

    private fun TestScope.shownWork(lock: Lock? = null): Pair<WorkModel, MutableList<WorkShown?>> {
        val shown = mutableListOf<WorkShown?>()
        val work = WorkModel({ 7uL }, this, StandardTestDispatcher(testScheduler), said::add, lock) { core }
        work.surface = WorkSurface { if (shown.isEmpty() || shown.last() != it) shown += it }
        return work to shown
    }

    @Test fun theSystemShowsWhatIsMadeAndThePhoneStaysAwakeForIt() = runTest {
        val lock = Lock()
        val (work, shown) = shownWork(lock)
        core.jobs = listOf("a", "b")
        core.calls += { it.progress("a", 40u); core.jobs = listOf("b"); true }
        core.calls += { core.jobs = listOf(); false }
        work.wake()
        advanceUntilIdle()
        assertEquals(WorkShown.Making(null, null, 1), shown[1])
        assertEquals(null to null, shown.first() to shown.last())
        val percents = shown.filterIsInstance<WorkShown.Making>().groupBy({ it.title }, { it.percent })
        assertEquals("only what a job has told itself", mapOf(null to listOf(null, null), "Chapter a" to listOf(40)), percents)
        assertEquals(listOf(true, false), lock.told)
    }

    /** Else the service would go, and could not come back in the background. */
    @Test fun whatWaitsForAListenerIsShownAndThePhoneMaySleep() = runTest {
        val lock = Lock()
        val (work, shown) = shownWork(lock)
        core.jobs = listOf("a")
        core.calls += { core.listens = true; false }
        work.wake()
        advanceUntilIdle()
        assertEquals(WorkShown.WaitsForListener, shown.last())
        assertEquals(false, lock.told.last())
        core.listens = false
        core.calls += { assertEquals(WorkShown.Making(null, null, 0), shown.last()); core.jobs = listOf(); false }
        work.wake()
        advanceUntilIdle()
        assertEquals(1, shown.drop(1).count { it == null })
    }

    @Test fun whoseTimeIsOverPausesUntilTheAppIsOpened() = runTest {
        val (work, shown) = shownWork()
        core.jobs = listOf("a")
        core.calls += { work.pause(); true }
        core.calls += { false }
        work.wake()
        runCurrent()
        assertEquals(WorkShown.Paused to listOf(true), shown.last() to core.paused)
        val called = core.called
        work.wake()
        runCurrent()
        assertEquals("nothing is done", called, core.called)
        core.calls.clear()
        core.calls += { assertEquals(WorkShown.Making(null, null, 0), shown.last()); core.jobs = listOf(); false }
        work.goOn()
        advanceUntilIdle()
        assertEquals(listOf(true, false) to null, core.paused to shown.last())
    }

    /** An entry has another title, which is no change of its job. */
    @Test fun whatChangesMeanwhileIsShown() = runTest {
        val (work, shown) = shownWork()
        core.jobs = listOf("a")
        core.calls += {
            it.progress("a", 40u)
            core.name = "Part"
            work.wake()
            true
        }
        core.calls += { core.jobs = listOf(); false }
        work.wake()
        advanceUntilIdle()
        assertEquals(WorkShown.Making("Part a", 40, 0), shown[shown.size - 2])
    }

    /** The job runs on, and its service could not come back in the background. */
    @Test fun whatCannotBeReadDoesNotEndTheService() = runTest {
        val (work, shown) = shownWork()
        core.jobs = listOf("a")
        core.calls += { core.isBroken = true; true }
        core.calls += {
            assertEquals(WorkShown.Making(null, null, 0), shown.last())
            core.isBroken = false
            core.jobs = listOf()
            false
        }
        work.wake()
        advanceUntilIdle()
        assertEquals(1, shown.drop(1).count { it == null })
    }

    /** A service that stays over work nobody does would never go. */
    @Test fun whatTheLibraryDoesNotLetItDoIsNotShown() = runTest {
        val (work, shown) = shownWork()
        core.jobs = listOf("a")
        core.calls += { throw IOException("Broken") }
        work.wake()
        advanceUntilIdle()
        assertNull(shown.last())
    }

    @Test fun theNotificationCancelsAllThatCanBeDone() = runTest {
        val library = library()
        core.jobs = listOf("a", "b")
        library.work.changed()
        runCurrent()
        // Nobody was shown this one.
        core.jobs += "c"
        library.cancelWork()
        runCurrent()
        assertEquals(listOf(listOf("a", "b")), core.cancelled)
    }

    @Test fun jobsAndTheEndOfListeningWakeIt() = runTest {
        val (fake, player) = FakeCore() to FakePlayer()
        val source = object : LibrarySource {
            override fun open() = Core(fake, player, core)
            override fun startOver() = open()
        }
        val library = LibraryModel(source, FakeSound(), FakeSettings(), backgroundScope, StandardTestDispatcher(testScheduler))
        library.open()
        runCurrent()
        // Jobs of an earlier run.
        assertEquals(1, core.called)
        // The place of the user is saved all the time, and is nothing to it.
        fake.changed(changes(places = setOf("a")))
        runCurrent()
        assertEquals(1, core.called)
        // The voice of a book, which its jobs depend on.
        fake.changed(changes(folders = setOf("a")))
        runCurrent()
        assertEquals(2 to 0, core.called to library.work.revision)
        fake.changed(Changes(emptySet(), emptySet(), emptySet(), emptySet(), emptySet(), setOf("a"), false))
        runCurrent()
        assertEquals(3 to 1, core.called to library.work.revision)

        for ((wants, called) in listOf(true to 3, true to 3, false to 4, false to 4)) {
            player.answer = { PlayerAnswer(emptyList(), null, false, wants) }
            library.player.send(PlayerEvent.CameToFront)
            runCurrent()
            assertEquals(called, core.called)
        }
    }

    private fun TestScope.library(player: FakePlayer = FakePlayer()): LibraryModel {
        val source = object : LibrarySource {
            override fun open() = Core(FakeCore(), player, core)
            override fun startOver() = open()
        }
        return LibraryModel(source, FakeSound(), FakeSettings(), backgroundScope, StandardTestDispatcher(testScheduler)).also { it.open() }
    }

    /** Once for each time the user wants it, whatever else is shown meanwhile. A job that was cancelled stays so. */
    @Test fun whoPlaysAChosenFileHasItAligned() = runTest {
        val player = FakePlayer()
        val library = library(player)
        fun shows(entry: String, isWanted: Boolean, waiting: WaitingFor = WaitingFor.FILE, seconds: Double = 0.0) {
            player.answer = {
                PlayerAnswer(emptyList(), shown(entry, isWanted = isWanted).copy(state = PlayerState.Waiting(waiting), seconds = seconds), false, false)
            }
            library.player.send(PlayerEvent.CameToFront)
            runCurrent()
        }
        shows("a", isWanted = false)
        assertEquals(listOf<String>(), core.listened)
        shows("a", isWanted = true)
        shows("a", isWanted = true, seconds = 1.0)
        assertEquals(listOf("a"), core.listened)
        shows("b", isWanted = true)
        shows("b", isWanted = false)
        shows("b", isWanted = true)
        shows("c", isWanted = true, WaitingFor.MODEL)
        assertEquals(listOf("a", "b", "b"), core.listened)
    }

    /** Paused, the entry has no need of its audio. */
    @Test fun onlyWhatPlaysKeepsItsAudio() = runTest {
        val player = FakePlayer()
        val library = library(player)
        val agreed = listOf(AgreedAudio("a", "1", false), AgreedAudio("b", "2", true))
        for (isWanted in listOf(true, false)) {
            player.answer = { PlayerAnswer(emptyList(), shown("a", isWanted = isWanted), false, false) }
            library.player.send(PlayerEvent.CameToFront)
            runCurrent()
            library.removeAudio(agreed)
            runCurrent()
        }
        assertEquals(listOf("a", null).map { agreed to it }, core.removed)
    }

    @Test fun aRecordingIsCopiedChosenAndThenAligned() = runTest {
        val library = library()
        val format = RecordingFormat(1.25, 64_000u, false)
        fun choose(entry: String, agreed: List<String>?, fetch: (File) -> String?): File {
            val copy = File.createTempFile("koro", null)
            library.chooseRecording(entry, format, agreed, copy, fetch = fetch)
            runCurrent()
            assertEquals(setOf<String>() to false, library.work.copying to copy.exists())
            return copy
        }
        choose("a", listOf("old")) { assertEquals(setOf("a"), library.work.copying); it.writeText("sound"); "Глава 1.mp3" }
        choose("b", null) { it.writeText("other"); null }
        assertEquals(listOf(listOf("a", "sound", "Глава 1.mp3"), listOf("b", "other", "Recording")), core.chosen)
        choose("new", emptyList()) { it.writeText("New recording"); "new.m4a" }
        choose("c", listOf()) { throw IOException("Broken") }
        assertEquals("Broken", library.problem)
        assertEquals(listOf(listOf("a") to listOf("old"), listOf("new") to emptyList()), core.aligned)
    }

    @Test fun aFailedCopyExplainsWhatWasSaved() = runTest {
        val library = library()
        val file = File.createTempFile("koro", null)
        library.chooseRecording("new", RecordingFormat(1.0, 64000u, false), emptyList(), file, fromDraft = true) {
            throw IOException("File removed")
        }
        runCurrent()
        assertEquals("The entry was saved without its recording. File removed", library.problem)
        assertEquals(0, core.aligned.size)
    }

    @Test fun playWaitsForTheFileThatIsCopied() = runTest {
        val player = FakePlayer()
        val library = library(player)
        val shown = shown("a").copy(state = PlayerState.Waiting(WaitingFor.FILE))
        player.answer = { PlayerAnswer(emptyList(), shown, false, false) }
        library.chooseRecording("a", RecordingFormat(1.0, 64_000u, false), null, File.createTempFile("koro", null)) {
            library.player.send(PlayerEvent.CameToFront)
            it.writeText("new")
            "new.mp3"
        }
        // The copy is a step of its own, and Play comes before it.
        library.player.send(PlayerEvent.CameToFront)
        runCurrent()
        assertEquals(listOf("a") to 1, core.listened to core.chosen.size)
    }

    /** Of a voice that was chosen and what is made with it, the voice is first. Nobody has to stay on the screen for it. */
    @Test fun changesOfJobsAreMadeInTurnWithThoseOfTheLibrary() = runTest {
        val (fake, held) = FakeCore() to Held()
        val source = object : LibrarySource {
            override fun open() = Core(fake, FakePlayer(), core)
            override fun startOver() = open()
        }
        val library = LibraryModel(source, FakeSound(), FakeSettings(), backgroundScope, held)
        library.open()
        fun all() { runCurrent(); while (held.waiting.isNotEmpty()) { held.waiting.removeFirst().run(); runCurrent() } }
        all()
        val done = mutableListOf<String>()
        library.change { done += "voice ${core.cancelled.size}" }
        for (number in 0 until 5) library.changeJobs { it.cancel(listOf("$number")) }
        library.change { done += "last ${core.cancelled.size}" }
        all()
        assertEquals(listOf("voice 0", "last 5"), done)
        assertEquals((0 until 5).map { listOf("$it") }, core.cancelled)
    }
}
