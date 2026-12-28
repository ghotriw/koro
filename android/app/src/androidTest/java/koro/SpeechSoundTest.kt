package koro

import androidx.test.ext.junit.runners.AndroidJUnit4
import kotlin.math.abs
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import uniffi.koro.PlayerAction
import uniffi.koro.SoundReport

/** Media3 with a source for speech does what the machine of the core takes for granted. */
@RunWith(AndroidJUnit4::class)
class SpeechSoundTest : SoundTest() {
    private fun speak(number: ULong = 1u, rate: Double = 1.0) = command(number, PlayerAction.Speak(rate, true))

    @Test fun itBeginsWhereTheUserIsOnceThereIsSound() {
        core.start = 3.0
        speak()
        Thread.sleep(300)
        assertTrue("$reports", reports.isEmpty())
        core.made = 20.0
        waitForTime(1u) { it > 3.3 }
        assertEquals(SoundReport.Loaded(null), reports.first().second)
        assertTrue("$times", times.all { it in 3.0..4.0 })
        assertEquals(0, count(SoundReport.RanDry))
    }

    /** Paused before there is any, and played again. */
    @Test fun aPauseBeforeTheFirstSoundIsNoEnd() {
        speak()
        Thread.sleep(100)
        command(2u, PlayerAction.Stop)
        core.start = 3.0
        core.made = 20.0
        Thread.sleep(300)
        assertTrue("$reports", reports.isEmpty())
        command(3u, PlayerAction.Start)
        waitForTime(1u) { it > 3.2 }
        assertTrue("$times", times.all { it in 3.0..4.0 })
    }

    @Test fun pausedItStandsAndGoesOnFromThere() {
        core.start = 1.0
        core.made = 20.0
        speak()
        waitForTime(1u) { it > 1.3 }
        command(2u, PlayerAction.Stop)
        val (last, told) = times.last() to reports.size
        Thread.sleep(300)
        assertEquals(told, reports.size)
        command(3u, PlayerAction.Start)
        waitForTime(1u, told) { it > last + 0.2 }
        val first = reports.drop(told).firstNotNullOf { (it.second as? SoundReport.Time)?.v1 }
        assertTrue("$last $first", first in last - 0.02..last + 0.15)
        assertEquals(0, count(SoundReport.RanDry))
    }

    /** The system would wait for more of it by itself, and it keeps the last moments of it until more comes. */
    @Test fun aShortPieceSoundsAndNothingOfItIsLost() {
        for (number in 1uL..8uL) {
            core.made = 0.08 + number.toInt() * 0.1
            speak(number)
            val dry = waitFor(number) { it == SoundReport.RanDry }
            Thread.sleep(200)
            assertEquals("$number $reports", dry + 1, reports.size)
            val last = times.last()
            assertEquals("$number $reports", core.made, last, 0.11)
            core.made = 20.0
            waitForTime(number, dry) { it > last + 0.1 }
            val next = reports.drop(dry).firstNotNullOf { (it.second as? SoundReport.Time)?.v1 }
            assertTrue("$last $next", next in last - 0.02..last + 0.08)
        }
    }

    /** So little that it is over, or stands, before anybody looks for the first time. */
    @Test fun aMomentOfSoundRunsDryToo() {
        for ((index, seconds) in listOf(0.005, 0.04, 0.04, 0.2, 0.3).withIndex()) {
            val number = index.toULong() + 1u
            busy = if (index > 1) 700 else 0
            core.made = seconds
            speak(number)
            val dry = waitFor(number) { it == SoundReport.RanDry }
            core.made = 20.0
            waitForTime(number, dry) { it > 0.3 }
            assertEquals("$reports", 1, reports.count { it == number to SoundReport.RanDry })
        }
    }

    /** The end of what is there is no end of the text. */
    @Test fun itRunsDryAndGoesOn() {
        core.made = 0.5
        speak()
        val dry = waitFor(1u) { it == SoundReport.RanDry }
        assertEquals(0.5, times.last(), 0.11)
        // Media3 takes ten seconds without a move for a fault.
        Thread.sleep(11_000)
        assertEquals("it is told once", dry + 1, reports.size)
        core.made = 20.0
        waitForTime(1u, dry) { it > 0.7 }
        assertEquals(1, count(SoundReport.RanDry))
        assertEquals(0, count(SoundReport.Ended))
    }

    /** What was dropped by a pause is made again, also what the system had already. */
    @Test fun itSaysSoWhenThereIsNothingToGoOnWith() {
        core.made = 20.0
        speak()
        waitForTime(1u) { it > 0.4 }
        command(2u, PlayerAction.Stop)
        core.start = times.last()
        core.made = 0.2
        val told = reports.size
        command(3u, PlayerAction.Start)
        val dry = waitFor(1u) { it == SoundReport.RanDry }
        assertEquals(told, dry)
        core.made = 20.0
        waitForTime(1u, dry) { it > 0.6 }
        assertTrue("$times", times.zipWithNext().all { (one, next) -> next >= one - 0.02 })
    }

    /** What is made before the core knows is not enough either. */
    @Test fun ranDryItWaitsForTheCore() {
        core.made = 0.5
        speak()
        val dry = waitFor(1u) { it == SoundReport.RanDry }
        core.made = 1.0
        Thread.sleep(1000)
        assertEquals("$reports", dry + 1, reports.size)
        core.made = 20.0
        waitForTime(1u, dry) { it > 1.0 }
    }

    @Test fun itEndsOnceAndASeekGoesOn() {
        core.made = 0.6
        core.isOver = true
        speak()
        val end = waitFor(1u) { it == SoundReport.Ended }
        assertEquals(0.6, times.last(), 0.1)
        Thread.sleep(300)
        assertEquals(end + 1, reports.size)
        // As the core says it: the focus of what has ended is let go.
        command(3u, PlayerAction.Activate)
        command(2u, PlayerAction.Seek(0.0, true))
        waitForTime(1u, end) { it in 0.1..0.6 }
        waitFor(1u, end + 1) { it == SoundReport.Ended }
        assertEquals(0, count(SoundReport.RanDry))
    }

    /** The core takes an end only from what is loaded. */
    @Test fun whatMakesNoSoundIsLoadedAndOver() {
        core.isOver = true
        speak()
        waitFor(1u) { it == SoundReport.Ended }
        assertEquals(listOf(SoundReport.Loaded(null), SoundReport.Ended), reports.map { it.second })
    }

    @Test fun aSeekToTheEndBeforeTheFirstSoundIsToldToo() {
        speak()
        command(2u, PlayerAction.Seek(5.0, true))
        core.start = 5.0
        core.isOver = true
        core.made = 5.0
        val end = waitFor(1u) { it == SoundReport.Ended }
        assertEquals(listOf(SoundReport.Loaded(null), SoundReport.Sought, SoundReport.Ended), reports.map { it.second })
        command(3u, PlayerAction.Seek(4.0, true))
        waitForTime(1u, end) { it > 4.1 }
    }

    @Test fun aSeekIsDoneAtOnce() {
        core.made = 60.0
        speak()
        waitForTime(1u) { it > 0.2 }
        val told = reports.size
        command(2u, PlayerAction.Seek(30.0, true))
        assertTrue(waitFor(2u) { it == SoundReport.Sought } <= told + 1)
        waitForTime(1u, told) { it > 30.2 }
        command(3u, PlayerAction.Seek(10.0, false))
        val paused = reports.size
        assertEquals(3uL to SoundReport.Sought, reports.last())
        Thread.sleep(300)
        assertEquals(paused, reports.size)
        command(4u, PlayerAction.Start)
        waitForTime(1u, paused) { it in 10.1..11.0 }
        assertFalse("$times", times.any { it > 11 && it < 30 })
        assertEquals(0, count(SoundReport.RanDry))
    }

    @Test fun aSeekBeforeTheFirstSoundIsToldAfterIt() {
        speak()
        command(2u, PlayerAction.Seek(5.0, true))
        // The core has moved the user already.
        core.start = 5.0
        core.made = 20.0
        waitForTime(1u) { it > 5.1 }
        assertEquals(listOf(1uL, 2uL), reports.take(2).map { it.first })
        assertTrue("$times", times.all { it >= 5 })
    }

    @Test fun theRateHolds() {
        core.made = 60.0
        speak(rate = 2.0)
        waitForTime(1u) { it > 0.5 }
        assertEquals(2.0, measuredRate(), 0.3)
        command(2u, PlayerAction.SetRate(1.0))
        Thread.sleep(1000)
        assertEquals(1.0, measuredRate(), 0.2)
    }

    @Test fun oneThatWasReplacedSaysNothing() {
        core.made = 20.0
        speak()
        waitForTime(1u) { it > 0.1 }
        val told = reports.size
        speak(2u)
        waitForTime(2u) { it > 0.2 }
        // A report could have come between the two lines.
        assertTrue(reports.drop(told + 1).none { it.first == 1uL })
        command(3u, PlayerAction.Unload)
        val last = reports.size
        Thread.sleep(300)
        assertEquals(last, reports.size)
    }

    @Test fun speechIsMadeAwayFromTheMainThread() {
        command(4u, PlayerAction.Make)
        waitFor(4u) { it == SoundReport.Made }
        core.makeFails = true
        command(5u, PlayerAction.Make)
        waitFor(5u) { it == SoundReport.MakeFailed }
        assertEquals(listOf(4uL, 5uL), core.makes)
        assertFalse(core.wasOnMain)
    }

    @Test fun theModelIsFreedOnceNobodyWantsIt() {
        core.refusals = 2
        val maker = SpeechMaker(idle = 300)
        for (number in 1uL..4uL) {
            instrumentation.runOnMainSync { maker.make(core, number) {} }
            Thread.sleep(100)
        }
        assertEquals("it is in use", 0, core.unloads)
        Thread.sleep(2000)
        assertEquals(3, core.unloads)
    }

    /** The second is asked for before the app hears that the first is done, and takes longer than the model is kept. */
    @Test fun theModelIsKeptAfterTheLastUse() {
        val maker = SpeechMaker(idle = 400)
        core.makeTakes = listOf(0, 700)
        instrumentation.runOnMainSync { for (number in 1uL..2uL) maker.make(core, number) {} }
        Thread.sleep(950)
        assertEquals("it was just used", 0, core.unloads)
        Thread.sleep(600)
        assertEquals(1, core.unloads)
    }
}
