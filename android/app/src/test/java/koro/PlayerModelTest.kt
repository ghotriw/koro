package koro

import java.io.IOException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.test.StandardTestDispatcher
import kotlinx.coroutines.test.TestScope
import kotlinx.coroutines.test.advanceUntilIdle
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test
import uniffi.koro.ButtonSource
import uniffi.koro.PlayerAction
import uniffi.koro.PlayerAnswer
import uniffi.koro.PlayerButton
import uniffi.koro.PlayerCommand
import uniffi.koro.PlayerEvent
import uniffi.koro.PlayerFailure
import uniffi.koro.PlayerState
import uniffi.koro.SoundReport
import uniffi.koro.Speech
import uniffi.koro.WaitingFor

@OptIn(ExperimentalCoroutinesApi::class)
class PlayerModelTest {
    private val core = FakeCore()
    private val player = FakePlayer()
    private val sound = FakeSound()
    private val settings = FakeSettings()

    private fun TestScope.library(): LibraryModel {
        val main = CoroutineScope(StandardTestDispatcher(testScheduler))
        return library(core, main, StandardTestDispatcher(testScheduler), player, sound, settings)
    }

    @Test fun eventsAndCommandsKeepTheirOrder() = runTest {
        settings.rate = 1.5
        val library = library()
        player.answer = { event ->
            val number = (event as? PlayerEvent.Sound)?.number
            PlayerAnswer(listOfNotNull(number?.let { PlayerCommand(it, PlayerAction.Start) }), null, false, false)
        }
        // Also what comes before the library is open.
        for (number in 1uL..50uL) sound.report(number, SoundReport.Ended)
        library.open()
        for (number in 51uL..100uL) sound.report(number, SoundReport.Ended)
        library.player.settle()
        assertEquals((1uL..100uL).toList(), sound.commands.map { it.number })
        val rate = PlayerEvent.Button(ButtonSource.System, PlayerButton.SetRate(1.5))
        assertEquals(listOf(rate, PlayerEvent.Launched), player.events.take(2))
    }

    @Test fun theRateIsKept() = runTest {
        library().player.press(PlayerButton.SetRate(0.8), ButtonSource.MiniPlayer)
        assertEquals(0.8, settings.rate)
    }

    @Test fun theVoiceIsKeptAndTold() = runTest {
        val chosen = Speech("phonon:Anna", 1.2)
        library().player.choose(chosen)
        assertEquals(chosen, settings.voice)
        val library = library()
        library.open()
        library.player.settle()
        assertEquals(listOf(PlayerEvent.VoiceChosen(chosen), PlayerEvent.Launched), player.events.take(2))
        assertEquals(chosen, library.player.voice)
    }

    @Test fun aFailureToStoreIsSaidAndStoringGoesOn() = runTest {
        val library = library()
        library.open()
        advanceUntilIdle()
        player.answer = { PlayerAnswer(emptyList(), null, true, false) }
        player.failure = IOException("Broken")
        library.player.send(PlayerEvent.CameToFront)
        advanceUntilIdle()
        assertEquals("Broken", library.problem)
        library.problem = null
        player.failure = null
        library.player.send(PlayerEvent.CameToFront)
        advanceUntilIdle()
        assertNull(library.problem)
        assertEquals(2, player.stored)
    }

    @Test fun theAppLeavesOnceAllIsStored() = runTest {
        val library = library()
        library.open()
        library.leave().join()
        assertEquals(PlayerEvent.WentToBackground, player.events.last())
        assertEquals(1, player.stored)
    }

    @Test fun theCoreHearsOfChanges() = runTest {
        val library = library()
        library.open()
        advanceUntilIdle()
        val changes = changes(entries = setOf("a"))
        core.changed(changes)
        advanceUntilIdle()
        assertEquals(PlayerEvent.LibraryChanged(changes), player.events.last())
    }

    @Test fun whatWasPassedOverIsSaidWhateverPlays() {
        val held = HeldEntry(PlayerState.Playing)
        assertEquals(0, held.messages(offeringVoices = false).size)
        assertEquals(listOf("Skipped “Broken”: the audio can't be played"), held.copy(skipped = "Broken").messages(offeringVoices = false).map { it.text })
        val waiting = held.copy(state = PlayerState.Waiting(WaitingFor.MODEL), skipped = "Broken")
        assertEquals(listOf("Skipped “Broken”: the audio can't be played"), waiting.messages(offeringVoices = true).map { it.text })
        assertEquals(2, waiting.messages(offeringVoices = false).size)
        val failed = held.copy(state = PlayerState.Failed(PlayerFailure.Unplayable), skipped = "Broken")
        assertEquals(listOf(true, false), failed.messages(offeringVoices = false).map { it.isFailure })
    }

    /** For a file nothing is made, and a pause needs nothing. */
    @Test fun itSaysThatSpeechIsMade() = runTest {
        val library = library()
        library.open()
        fun prepares(state: PlayerState, canSeek: Boolean): Boolean {
            player.answer = { PlayerAnswer(emptyList(), shown("a").copy(state = state, canSeek = canSeek), false, false) }
            library.player.send(PlayerEvent.CameToFront)
            advanceUntilIdle()
            return library.player.held.preparesSpeech
        }
        assertEquals(true, prepares(PlayerState.Preparing, canSeek = false))
        assertEquals(false, prepares(PlayerState.Preparing, canSeek = true))
        assertEquals(false, prepares(PlayerState.Playing, canSeek = false))
    }

    /** While speech is made nothing sounds, and nothing else keeps the phone awake. */
    @Test fun thePhoneStaysAwakeOnlyWhileItPlaysOrIsAboutTo() = runTest {
        val awake = FakeAwake()
        val scheduler = StandardTestDispatcher(testScheduler)
        val library = library(core, CoroutineScope(scheduler), scheduler, player, awake = awake)
        library.open()
        val states = listOf(
            PlayerState.Preparing, PlayerState.Playing, PlayerState.Paused, PlayerState.Playing, PlayerState.Waiting(WaitingFor.MODEL),
            PlayerState.Playing, PlayerState.Finished, PlayerState.Idle)
        val held = states.map { state ->
            player.answer = { PlayerAnswer(emptyList(), shown("a").copy(state = state), false, false) }
            library.player.send(PlayerEvent.CameToFront)
            advanceUntilIdle()
            awake.isHeld
        }
        assertEquals(listOf(true, true, false, true, false, true, false, false), held)
    }

    /** What it waits for may come when the headphones are gone. */
    @Test fun theSoundKnowsThatItIsWantedAlsoWhileItWaits() = runTest {
        val library = library()
        library.open()
        for (isWanted in listOf(true, false)) {
            player.answer = { PlayerAnswer(emptyList(), shown("a", isWanted = isWanted).copy(state = PlayerState.Waiting(WaitingFor.MODEL)), false, false) }
            library.player.send(PlayerEvent.CameToFront)
            advanceUntilIdle()
            assertEquals(isWanted, sound.isWanted)
        }
    }

    @Test fun whatTheSystemDoesIsAnEvent() = runTest {
        val library = library()
        library.open()
        sound.happened(PlayerEvent.OutputLost)
        advanceUntilIdle()
        assertEquals(PlayerEvent.OutputLost, player.events.last())
    }

    @Test fun theMiniPlayerIsForWhatTheScreenDoesNotShow() {
        val held = HeldEntry(PlayerState.Paused, entry = "a")
        assertEquals(listOf(true, true, false), listOf(null, "b", "a").map(held::hasMiniPlayer))
        assertEquals(listOf(false, false), listOf(held.copy(isPreview = true), HeldEntry()).map { it.hasMiniPlayer(null) })
    }

    @Test fun timesAreWrittenShort() {
        assertEquals(listOf("0:00", "0:59", "1:00:01", "0:00"), listOf(-1.0, 59.9, 3601.0, Double.NaN).map(::time))
    }
}
