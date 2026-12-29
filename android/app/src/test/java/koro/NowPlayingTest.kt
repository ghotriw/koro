package koro

import koro.NowPlaying.Progress
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.test.StandardTestDispatcher
import kotlinx.coroutines.test.advanceUntilIdle
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test
import uniffi.koro.Contents
import uniffi.koro.Folder
import uniffi.koro.FolderKind
import uniffi.koro.PlayerAnswer
import uniffi.koro.PlayerEvent
import uniffi.koro.PlayerShown
import uniffi.koro.PlayerState
import uniffi.koro.WaitingFor

@OptIn(ExperimentalCoroutinesApi::class)
class NowPlayingTest {
    private class FakeSurface : NowPlayingSurface {
        var content: NowPlaying.Content? = null
        var seconds: Double? = null
        /** Whether each time it was told was another one than expected. */
        val told = mutableListOf<Boolean>()
        override fun show(content: NowPlaying.Content, seconds: Double?, jumps: Boolean) {
            this.content = content
            this.seconds = seconds
            told += jumps
        }
        override fun withdraw() { content = null }
    }

    private var now = 1_000_000L
    private val surface = FakeSurface()
    private val nowPlaying = NowPlaying { now }.also { it.surface = surface }
    private val emma = folder("Emma")

    private fun folder(name: String, cover: String? = null) =
        Folder(
            id = "book", parent = null, name = name, icon = "book.fill", kind = FolderKind.BOOK, isImportedBook = true, createdAt = 0,
            cover = cover, continuousPlayback = true, credits = emptyList(), language = null, description = null,
            contents = Contents(0u, 0u, 1u), members = 1u, itemCount = 1u, lastActivityAt = 0, lastEntry = null, readingPlace = null,
            speech = null,
        )

    private fun file(state: PlayerState = PlayerState.Playing, at: Double = 0.0, rate: Double = 1.0) =
        shown("a").copy(state = state, title = "Chapter", seconds = at, rate = rate)
    private fun speech(state: PlayerState) = file(state, 7.0).copy(canSeek = false)

    /** Whether the system hears of it. */
    private fun tells(shown: PlayerShown, after: Double = 0.0): Boolean {
        now += (after * 1000).toLong()
        val before = surface.told.size
        nowPlaying.show(shown, emma)
        return surface.told.size > before
    }

    @Test fun nothingIsShownThatIsNotOffered() {
        assertEquals(false, tells(file(PlayerState.Paused).copy(isOffered = false)))
        nowPlaying.foldersChanged { emma }
        assertNull(surface.content)
    }

    @Test fun itIsWithdrawnOnceThePlayerLetsTheEntryGo() {
        tells(file())
        assertEquals("Chapter" to "Emma", surface.content!!.let { it.title to it.folder })
        tells(file(PlayerState.Idle).copy(isOffered = false))
        assertNull(surface.content)
        assertEquals("the same entry is shown again", true, tells(file()))
    }

    @Test fun theSystemIsNotToldAgainOfWhatDidNotChange() {
        tells(file())
        assertEquals(false, tells(file(at = 0.1), after = 0.1))
        assertEquals(true, tells(file(at = 0.1).copy(title = "Other")))
        assertEquals(true, tells(file(at = 0.1).copy(title = "Other", canGoNext = false)))
        assertEquals(listOf(false, false, false), surface.told)
    }

    @Test fun theTimeIsToldAgainOnlyWhenItStrays() {
        tells(file(at = 10.0, rate = 2.0))
        // Five seconds at double rate lead to 20.
        assertEquals(false, tells(file(at = 20.4, rate = 2.0), after = 5.0))
        assertEquals(true, tells(file(at = 15.0, rate = 2.0), after = 5.0))
        assertEquals(true, surface.told.last())
        // From then on that counts.
        assertEquals(false, tells(file(at = 25.0, rate = 2.0), after = 5.0))
        assertEquals(true, tells(file(at = 25.0, rate = 1.0)))
        assertEquals(25.0, surface.seconds)
        assertEquals("the time is as expected", false, surface.told.last())
    }

    @Test fun aPauseStandsStill() {
        tells(file(PlayerState.Paused, at = 10.0, rate = 2.0))
        assertEquals(false, tells(file(PlayerState.Paused, at = 10.0, rate = 2.0), after = 60.0))
        assertEquals(true, tells(file(PlayerState.Paused, at = 5.0, rate = 2.0), after = 1.0))
    }

    @Test fun anotherEntryIsNoJump() {
        tells(file(at = 100.0))
        assertEquals(true, tells(file().copy(entry = "b")))
        assertEquals(false, surface.told.last())
    }

    @Test fun speechHasNoTimeAndSaysWhileItIsPrepared() {
        tells(speech(PlayerState.Preparing))
        var content = surface.content!!
        assertEquals(listOf("Preparing speech… · Emma", null, Progress.PREPARING, false), content.run { listOf(folder, duration, progress, canSeek) })
        assertNull(surface.seconds)
        tells(speech(PlayerState.Playing))
        content = surface.content!!
        assertEquals(listOf("Emma", Progress.PLAYING), content.run { listOf(folder, progress) })
        assertEquals(false, tells(speech(PlayerState.Playing), after = 60.0))
        assertEquals("from speech to a file of the same entry", true, tells(file(at = 7.0)))
    }

    /** Waiting is no playing, also when the user pressed Play: what it waits for may never come. */
    @Test fun whatWaitsStandsAndSaysWhy() {
        tells(speech(PlayerState.Waiting(WaitingFor.MODEL)))
        assertEquals("The voice is not on this device yet · Emma", surface.content!!.folder)
        assertEquals(Progress.PAUSED, surface.content!!.progress)
        tells(file(PlayerState.Preparing))
        assertEquals("a file is there in a moment", "Emma", surface.content!!.folder)
        tells(file(PlayerState.Finished))
        assertEquals(Progress.PAUSED, surface.content!!.progress)
    }

    @Test fun aFolderCanHaveAnotherNameAndCover() {
        nowPlaying.show(file(at = 3.0), null)
        assertEquals("Koro", surface.content!!.folder)
        now += 2000
        nowPlaying.foldersChanged { if (it == "book") folder("Emma", "/cover.jpg") else null }
        assertEquals("Emma" to "/cover.jpg", surface.content!!.let { it.folder to it.cover })
        assertEquals("the time goes on meanwhile", 5.0, surface.seconds)
        val count = surface.told.size
        nowPlaying.foldersChanged { folder("Emma", "/cover.jpg") }
        assertEquals(count, surface.told.size)
    }

    @Test fun theLibraryTellsItOfThePlayerAndItsFolders() = runTest {
        val (core, player) = FakeCore() to FakePlayer()
        core.folders = listOf(emma)
        val main = StandardTestDispatcher(testScheduler)
        val library = library(core, CoroutineScope(main), main, player)
        library.nowPlaying.surface = surface
        library.open()
        advanceUntilIdle()
        player.answer = { PlayerAnswer(emptyList(), file(PlayerState.Paused), false, false) }
        library.player.send(PlayerEvent.CameToFront)
        advanceUntilIdle()
        assertEquals("Emma", surface.content!!.folder)
        core.folders = listOf(folder("Persuasion"))
        core.changed(changes(folders = setOf("book")))
        advanceUntilIdle()
        assertEquals("Persuasion", surface.content!!.folder)
    }

    @Test fun theInitialIsNoNumber() {
        assertEquals(listOf("E", "4", "", "Ж"), listOf("05 - emma", "42", "", "жизнь").map(::initial))
    }
}
