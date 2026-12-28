package koro

import android.media.AudioManager
import androidx.test.ext.junit.runners.AndroidJUnit4
import org.junit.Assert.assertEquals
import org.junit.Test
import org.junit.runner.RunWith
import uniffi.koro.PlayerAction
import uniffi.koro.PlayerEvent
import uniffi.koro.SoundReport

/** The sound and the focus: nothing sounds without it, and nothing goes on by itself. */
@RunWith(AndroidJUnit4::class)
class FocusTest : SoundTest() {
    private fun speak(number: ULong = 1u, made: Double = 60.0) {
        core.made = made
        command(number, PlayerAction.Speak(1.0, true))
        wants(true)
    }
    private fun happens(event: PlayerEvent) = instrumentation.runOnMainSync { focus.happened(event) }
    private fun isSilent(): Boolean {
        Thread.sleep(200)
        val before = times.size
        Thread.sleep(400)
        return times.size == before
    }

    @Test fun aSoundWaitsForTheFocus() {
        command(2u, PlayerAction.Deactivate)
        focus.waits = true
        speak()
        // The core can say it after the sound.
        command(3u, PlayerAction.Activate)
        assertEquals(true, isSilent())
        assertEquals(0, count(SoundReport.Activated))
        instrumentation.runOnMainSync { focus.waiting!!(true) }
        waitForTime(1u) { it > 0.1 }
        assertEquals(1, count(SoundReport.Activated))
    }

    @Test fun afterARefusalItWaitsForTheNextPlay() {
        command(2u, PlayerAction.Deactivate)
        focus.isGranted = false
        speak()
        command(3u, PlayerAction.Activate)
        waitFor(3u) { it == SoundReport.ActivationFailed }
        assertEquals(true, isSilent())
        focus.isGranted = true
        command(4u, PlayerAction.Activate)
        waitForTime(1u) { it > 0.1 }
    }

    @Test fun aLateFocusDoesNotUndoAPause() {
        command(2u, PlayerAction.Deactivate)
        focus.waits = true
        speak()
        command(3u, PlayerAction.Activate)
        command(4u, PlayerAction.Stop)
        assertEquals(null, focus.waiting)
        assertEquals(true, isSilent())
    }

    @Test fun itStopsAtOnceAndGoesOnOnlyWhenTheCoreSaysSo() {
        speak()
        waitForTime(1u) { it > 0.1 }
        for (event in listOf(PlayerEvent.InterruptionBegan, PlayerEvent.OutputLost)) {
            assertEquals(true, focus.hearsOutput)
            happens(event)
            assertEquals(true, isSilent())
            assertEquals(event, events.last())
            assertEquals("a pause keeps the focus", true, focus.isHeld)
            // Also when the focus is there again.
            command(5u, PlayerAction.Activate)
            assertEquals(true, isSilent())
            val before = reports.size
            command(6u, PlayerAction.Start)
            waitFor(1u, before) { it is SoundReport.Time }
        }
    }

    /** The core may have answered something else before it hears that the output is gone. */
    @Test fun anOlderAnswerDoesNotSoundOnTheSpeaker() {
        speak()
        waitForTime(1u) { it > 0.1 }
        happens(PlayerEvent.OutputLost)
        command(5u, PlayerAction.Seek(5.0, true))
        assertEquals(true, isSilent())
        speak(6u)
        assertEquals(true, isSilent())
        // The next Play of the user.
        command(7u, PlayerAction.Activate)
        waitForTime(6u) { it > 0.1 }
    }

    /** After a long call the service has left the foreground, and the system may refuse. */
    @Test fun afterAnInterruptionItWaitsForTheFocusToo() {
        speak()
        waitForTime(1u) { it > 0.1 }
        happens(PlayerEvent.InterruptionBegan)
        focus.waits = true
        happens(PlayerEvent.InterruptionEnded(true))
        command(5u, PlayerAction.Activate)
        command(6u, PlayerAction.Start)
        assertEquals(true, isSilent())
        val before = reports.size
        instrumentation.runOnMainSync { focus.waiting!!(true) }
        waitFor(1u, before) { it is SoundReport.Time }
    }

    @Test fun headphonesThatGoAsACallEndsLeaveItSilent() {
        speak()
        waitForTime(1u) { it > 0.1 }
        happens(PlayerEvent.InterruptionBegan)
        wants(false)
        happens(PlayerEvent.InterruptionEnded(true))
        assertEquals("the core has not gone on yet", true, focus.hearsOutput)
        happens(PlayerEvent.OutputLost)
        // Its answer to the end of the call.
        val before = reports.size
        command(5u, PlayerAction.Activate)
        command(6u, PlayerAction.Start)
        Thread.sleep(200)
        command(7u, PlayerAction.Stop)
        assertEquals(0, reports.drop(before).count { it.second is SoundReport.Time })
        Thread.sleep(300)
        assertEquals(false, focus.hearsOutput)
        command(8u, PlayerAction.Activate)
        command(9u, PlayerAction.Start)
        waitFor(1u, before) { it is SoundReport.Time }
    }

    @Test fun headphonesThatGoDuringACallLeaveItSilentWhenTheFocusIsBack() {
        speak()
        waitForTime(1u) { it > 0.1 }
        happens(PlayerEvent.InterruptionBegan)
        happens(PlayerEvent.OutputLost)
        happens(PlayerEvent.InterruptionEnded(true))
        // An answer from before all that.
        command(5u, PlayerAction.Seek(5.0, true))
        assertEquals(true, isSilent())
    }

    /** The system gave it back, but the service could not come to the foreground. */
    @Test fun aFocusThatCannotBeUsedIsLetGo() {
        speak()
        waitForTime(1u) { it > 0.1 }
        happens(PlayerEvent.InterruptionBegan)
        focus.waits = true
        happens(PlayerEvent.InterruptionEnded(true))
        command(5u, PlayerAction.Activate)
        command(6u, PlayerAction.Start)
        Thread.sleep(500)
        assertEquals(true, focus.isHeld)
        instrumentation.runOnMainSync { focus.waiting!!(false) }
        waitFor(5u) { it == SoundReport.ActivationFailed }
        command(7u, PlayerAction.Stop)
        wants(false)
        assertEquals(false, focus.isHeld)
        assertEquals(false, focus.hearsOutput)
    }

    @Test fun headphonesAreListenedToWhileItWaits() {
        wants(true)
        assertEquals(true, focus.hearsOutput)
        wants(false)
        assertEquals(false, focus.hearsOutput)
    }

    /** The core goes on to the next chapter before it hears of the call, and plays that after it. */
    @Test fun aCallBetweenTwoChaptersIsAnInterruptionToo() {
        core.isOver = true
        speak(made = 0.5)
        waitFor(1u) { it == SoundReport.Ended }
        happens(PlayerEvent.InterruptionBegan)
        command(2u, PlayerAction.Speak(1.0, true))
        command(3u, PlayerAction.Stop)
        wants(false)
        assertEquals(true, focus.hearsOutput)
        happens(PlayerEvent.InterruptionEnded(false))
        Thread.sleep(500)
        assertEquals(false, focus.hearsOutput)
    }

    /** Such as the last of a collection: the core goes back to the one before, which stays finished. */
    @Test fun theFocusIsLetGoWhenNothingMoreCanBePlayed() {
        core.isOver = true
        speak(made = 0.5)
        waitFor(1u) { it == SoundReport.Ended }
        core.isOver = false
        speak(2u)
        Thread.sleep(500)
        assertEquals("the next one wants it", true, focus.isHeld)
        command(3u, PlayerAction.Load("/missing.mp3", 0.0, 1.0, true, null))
        waitFor(3u) { it == SoundReport.Failed }
        command(4u, PlayerAction.Speak(1.0, false))
        Thread.sleep(500)
        assertEquals(false, focus.isHeld)
    }

    @Test fun aFocusThatComesBackIsLetGoWhenNobodyWantsIt() {
        speak()
        waitForTime(1u) { it > 0.1 }
        happens(PlayerEvent.InterruptionBegan)
        assertEquals("headphones can go during a call", true, focus.hearsOutput)
        happens(PlayerEvent.InterruptionEnded(true))
        // The core goes on.
        command(7u, PlayerAction.Activate)
        command(8u, PlayerAction.Start)
        Thread.sleep(500)
        assertEquals(true, focus.isHeld)
        happens(PlayerEvent.InterruptionBegan)
        wants(false)
        happens(PlayerEvent.InterruptionEnded(true))
        // The user pressed Pause meanwhile, so it does not.
        Thread.sleep(500)
        assertEquals(false, focus.isHeld)
        assertEquals(false, focus.hearsOutput)
    }

    @Test fun theFocusOfWhatIsFinishedIsLetGoButNotOnTheWayToTheNext() {
        core.isOver = true
        speak(made = 0.5)
        waitFor(1u) { it == SoundReport.Ended }
        core.isOver = false
        speak(2u)
        Thread.sleep(500)
        assertEquals(true, focus.isHeld)
        waitForTime(2u) { it > 0.1 }
        core.isOver = true
        speak(3u, made = 0.5)
        waitFor(3u) { it == SoundReport.Ended }
        wants(false)
        Thread.sleep(500)
        assertEquals(false, focus.isHeld)
        assertEquals(false, focus.hearsOutput)
    }

    @Test fun aChangeOfTheFocusIsAnInterruption() {
        val told = mutableListOf<PlayerEvent>()
        val real = AudioFocus(instrumentation.targetContext).apply { happened = { told += it } }
        fun events(change: Int): List<PlayerEvent> {
            told.clear()
            real.changed(change)
            return told.toList()
        }
        val (began, over) = PlayerEvent.InterruptionBegan to PlayerEvent.InterruptionEnded(false)
        assertEquals(listOf(began), events(AudioManager.AUDIOFOCUS_LOSS_TRANSIENT))
        assertEquals(listOf(began), events(AudioManager.AUDIOFOCUS_LOSS_TRANSIENT_CAN_DUCK))
        assertEquals(listOf(PlayerEvent.InterruptionEnded(true)), events(AudioManager.AUDIOFOCUS_GAIN))
        assertEquals("another player took over", listOf(began, over), events(AudioManager.AUDIOFOCUS_LOSS))
    }
}
