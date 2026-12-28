package koro

import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import java.io.File
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.util.UUID
import kotlin.math.abs
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import uniffi.koro.PlayerAction
import uniffi.koro.PlayerCommand
import uniffi.koro.SoundReport

/** Media3 does what the machine of the core takes for granted. Nothing is heard. */
@RunWith(AndroidJUnit4::class)
class FileSoundTest {
    private val instrumentation = InstrumentationRegistry.getInstrumentation()
    private val folder = File(instrumentation.targetContext.cacheDir, UUID.randomUUID().toString()).apply { mkdirs() }
    private val sound = FileSound(instrumentation.targetContext, isMuted = true)
    /** Filled on the main thread. */
    private val told = mutableListOf<Pair<ULong, SoundReport>>()
    private val reports get() = synchronized(told) { told.toList() }
    private val times get() = reports.mapNotNull { (it.second as? SoundReport.Time)?.v1 }

    init { sound.report = { number, report -> synchronized(told) { told += number to report } } }

    @After fun end() {
        command(1000u, PlayerAction.Unload)
        command(1001u, PlayerAction.DropPrepared)
        folder.deleteRecursively()
    }

    /** Silence that takes so long. */
    private fun file(seconds: Double): String {
        val length = (seconds * 8000).toInt() * 2
        val bytes = ByteBuffer.allocate(44 + length).order(ByteOrder.LITTLE_ENDIAN)
        bytes.put("RIFF".toByteArray()).putInt(36 + length).put("WAVEfmt ".toByteArray()).putInt(16).putShort(1).putShort(1)
        bytes.putInt(8000).putInt(16000).putShort(2).putShort(16).put("data".toByteArray()).putInt(length)
        return File(folder, "${UUID.randomUUID()}.wav").apply { writeBytes(bytes.array()) }.path
    }

    private fun command(number: ULong, action: PlayerAction) =
        instrumentation.runOnMainSync { sound.carryOut(PlayerCommand(number, action)) }

    private fun load(number: ULong, file: String, from: Double = 0.0, plays: Boolean = true, prepared: ULong? = null, rate: Double = 1.0) =
        command(number, PlayerAction.Load(file, from, rate, plays, prepared))

    /** Waits for a report, and gives its place among all. */
    private fun waitFor(number: ULong, matches: (SoundReport) -> Boolean): Int {
        repeat(1000) {
            val index = reports.indexOfFirst { it.first == number && matches(it.second) }
            if (index >= 0) return index
            Thread.sleep(10)
        }
        throw AssertionError("$number was not told: $reports")
    }

    private fun waitForTime(number: ULong, matches: (Double) -> Boolean) = waitFor(number) { it is SoundReport.Time && matches(it.v1) }

    @Test fun itStartsWhereItShouldAndTellsNoTimeFromBefore() {
        load(1u, file(5.0), from = 2.0)
        waitForTime(1u) { it > 2.3 }
        val loaded = reports.first().second as SoundReport.Loaded
        assertEquals(5.0, loaded.v1!!, 0.01)
        assertTrue("$times", times.all { it >= 1.99 })
    }

    @Test fun speechEndsTheFileBeforeIt() {
        load(1u, file(5.0))
        waitForTime(1u) { it > 0.1 }
        command(2u, PlayerAction.Speak(1.0, true))
        command(3u, PlayerAction.Make)
        // Until the app can speak.
        waitFor(2u) { it == SoundReport.Failed }
        val count = times.size
        Thread.sleep(300)
        assertEquals(count, times.size)
    }

    @Test fun pausedItStands() {
        load(1u, file(5.0), from = 2.0, plays = false)
        waitFor(1u) { it is SoundReport.Loaded }
        Thread.sleep(200)
        assertTrue("$times", times.all { abs(it - 2) < 0.01 })
        command(2u, PlayerAction.Start)
        waitForTime(1u) { it > 2.2 }
        command(3u, PlayerAction.Stop)
        val last = times.last()
        Thread.sleep(300)
        assertEquals(last, times.last(), 0.0)
    }

    @Test fun aSeekBeforeItIsLoadedIsWhereItStarts() {
        load(1u, file(5.0), from = 1.0)
        command(2u, PlayerAction.Seek(3.0, true))
        command(3u, PlayerAction.Seek(4.0, true))
        waitFor(3u) { it == SoundReport.Sought }
        waitForTime(1u) { it > 4.1 }
        assertTrue("$times", times.all { it >= 3.99 })
    }

    /** Back to the beginning, while it still goes to where it should have started. */
    @Test fun aSeekToTheBeginningReplacesTheStart() {
        val file = file(5.0)
        for (delay in 0L..60L step 6) {
            synchronized(told) { told.clear() }
            val number = (delay * 10 + 1).toULong()
            load(number, file, from = 3.0, plays = false)
            Thread.sleep(delay)
            command(number + 1u, PlayerAction.Seek(0.0, false))
            waitFor(number + 1u) { it == SoundReport.Sought }
            command(number + 2u, PlayerAction.Start)
            waitForTime(number) { it > 0.05 }
            assertTrue("after $delay ms: $times", times.all { it < 1 })
        }
    }

    /** One of them is replaced, and no time from before the last is told after it. */
    @Test fun seeksOneAfterTheOther() {
        load(1u, file(20.0))
        waitForTime(1u) { it > 0.1 }
        for (number in 2uL..10uL) command(number, PlayerAction.Seek(number.toDouble(), true))
        val sought = waitFor(10u) { it == SoundReport.Sought }
        waitForTime(1u) { it > 10.1 }
        val after = reports.drop(sought).mapNotNull { (it.second as? SoundReport.Time)?.v1 }
        assertTrue("$after", after.all { it in 9.99..12.0 })
    }

    @Test fun itPlaysAgainAfterItsEnd() {
        load(1u, file(1.0), from = 0.7)
        val end = waitFor(1u) { it == SoundReport.Ended }
        command(2u, PlayerAction.Seek(0.2, true))
        val sought = waitFor(2u) { it == SoundReport.Sought }
        assertTrue(sought > end)
        waitForTime(1u) { it in 0.3..0.6 }
        assertEquals(1, reports.count { it.second == SoundReport.Ended })
    }

    @Test fun aSeekToTheEndEndsIt() {
        load(1u, file(3.0))
        waitForTime(1u) { it > 0.1 }
        command(2u, PlayerAction.Seek(3.0, true))
        val end = waitFor(1u) { it == SoundReport.Ended }
        assertTrue(waitFor(2u) { it == SoundReport.Sought } < end)
    }

    /** Paused sound that is brought to the end has not ended, until it should play. */
    @Test fun pausedAtTheEndItEndsOnceItPlays() {
        load(1u, file(3.0), plays = false)
        command(2u, PlayerAction.Seek(3.0, false))
        waitFor(2u) { it == SoundReport.Sought }
        Thread.sleep(300)
        assertTrue(reports.none { it.second == SoundReport.Ended })
        command(3u, PlayerAction.Start)
        waitFor(1u) { it == SoundReport.Ended }
    }

    @Test fun thePreparedFileIsTakenOver() {
        load(1u, file(5.0))
        val next = file(3.0)
        command(2u, PlayerAction.Prepare(next))
        waitFor(2u) { it == SoundReport.Prepared }
        load(3u, next, prepared = 2u)
        val loaded = waitFor(3u) { it is SoundReport.Loaded }
        waitForTime(3u) { it > 0.1 }
        // The one before says nothing any more.
        assertTrue(reports.drop(loaded).none { it.first == 1uL })
    }

    @Test fun whatIsNoAudioFails() {
        val file = File(folder, "broken.m4a").apply { writeText("no audio") }.path
        command(1u, PlayerAction.Prepare(file))
        waitFor(1u) { it == SoundReport.PrepareFailed }
        load(2u, file)
        waitFor(2u) { it == SoundReport.Failed }
        load(3u, File(folder, "missing.m4a").path)
        waitFor(3u) { it == SoundReport.Failed }
        // It is taken over as it failed.
        command(4u, PlayerAction.Prepare(file))
        waitFor(4u) { it == SoundReport.PrepareFailed }
        load(5u, file, prepared = 4u)
        waitFor(5u) { it == SoundReport.Failed }
        command(6u, PlayerAction.Start)
        assertEquals(5, reports.size)
    }

    /** An MP3 of 26 seconds whose first half has four times as many bytes as the second, and which says nothing of that. In front
     * of it is a tag with what looks like a frame, and it breaks off. */
    private fun mp3(): String {
        fun frame(bitrate: Int, size: Int) = ByteArray(size).also {
            it[0] = 0xFF.toByte()
            it[1] = 0xFB.toByte()
            it[2] = (bitrate shl 4).toByte()
        }
        val tag = "ID3".toByteArray() + byteArrayOf(4, 0, 0, 0, 0, 1, 0) + ByteArray(28) + frame(9, 100)
        val file = File(folder, "variable.mp3")
        file.outputStream().use { out ->
            out.write(tag)
            repeat(500) { out.write(frame(9, 417)) }
            repeat(500) { out.write(frame(1, 104)) }
            // And it breaks off inside a frame.
            out.write(byteArrayOf(0, 0, 0) + frame(1, 104).copyOf(50))
        }
        return file.path
    }

    /** A place in it is where the word is, and not where an even file would have it. */
    @Test fun anMp3OfVariableBitRateHasExactTimes() {
        val seconds = 1000 * 1152 / 44100.0
        load(1u, mp3(), from = seconds - 2)
        waitFor(1u) { it is SoundReport.Loaded }
        val loaded = reports.first().second as SoundReport.Loaded
        assertEquals(seconds, loaded.v1!!, 0.01)
        waitForTime(1u) { it > seconds - 1.9 }
        val (first, started) = times.last() to System.nanoTime()
        waitFor(1u) { it == SoundReport.Ended }
        // As long as the rest of it is.
        assertEquals(seconds - first, (System.nanoTime() - started) / 1e9, 0.4)
        // Back, where the other half is.
        command(2u, PlayerAction.Seek(5.0, false))
        waitFor(2u) { it == SoundReport.Sought }
        command(3u, PlayerAction.Seek(seconds - 1, true))
        val again = waitFor(3u) { it == SoundReport.Sought }
        val sought = System.nanoTime()
        repeat(300) { if (reports.drop(again).none { it.second == SoundReport.Ended }) Thread.sleep(10) }
        assertEquals(1.0, (System.nanoTime() - sought) / 1e9, 0.5)
    }

    @Test fun theRateHolds() {
        load(1u, file(20.0), rate = 2.0)
        waitForTime(1u) { it > 0.5 }
        val (start, clock) = times.last() to System.nanoTime()
        Thread.sleep(1500)
        val rate = (times.last() - start) / ((System.nanoTime() - clock) / 1e9)
        assertEquals(2.0, rate, 0.3)
    }
}
