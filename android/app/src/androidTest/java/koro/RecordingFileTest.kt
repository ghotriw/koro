package koro

import android.media.MediaCodec
import android.media.MediaExtractor
import android.media.MediaFormat
import android.os.SystemClock
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import java.io.File
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.util.UUID
import kotlin.math.abs
import kotlin.math.sin
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import uniffi.koro.Conversion
import uniffi.koro.EncoderException
import uniffi.koro.RecordingConverter
import uniffi.koro.RecordingFormat

/** The recordings of six seconds have a click at the very start, at 2 s on the left, at 4 s on the right, and 10 ms before the end. */
@RunWith(AndroidJUnit4::class)
class RecordingFileTest {
    private val instrumentation = InstrumentationRegistry.getInstrumentation()
    private val folder = File(instrumentation.targetContext.cacheDir, UUID.randomUUID().toString()).apply { mkdirs() }

    @Test fun nothingGetsLostAndEverySideStays() {
        for (name in listOf("clicks.mp3", "clicks.m4a", "clicks-he.m4a", "clicks.opus", "clicks.flac", "clicks.wav")) {
            for (isStereo in listOf(true, false)) {
                val (to, _) = convert(recording(name), format(isStereo = isStereo))
                val heard = Sound(to)
                val said = "$name, stereo: $isStereo"
                assertEquals(said, if (isStereo) 2 else 1, heard.channels.size)
                assertEquals(said, 6.0, heard.seconds, 0.1)
                heard.channels[0].assertClicks(said, if (isStereo) listOf(0.0, 2.0, 5.99) else listOf(0.0, 2.0, 4.0, 5.99))
                if (isStereo) heard.channels[1].assertClicks(said, listOf(0.0, 4.0, 5.99))
            }
        }
    }

    /** Android leaves out 6.5 ms too much at its start. The words are looked for in the file that is made, so nothing is beside its time. */
    @Test fun opusInAnMp4FileIsRead() =
        Sound(convert(recording("clicks-opus.mp4"), format(), skip = 1.0).first).channels[0].assertClicks("Opus", listOf(1.0, 3.0, 4.99), most = 0.01)

    /** The sound that the user took out of an MP4 file is still in it. A list of edits says what is heard. */
    @Test fun whatWasCutOutStaysOut() {
        fun heard(name: String, seconds: Double, clicks: List<Double>, skip: Double = 0.0) {
            val (to, converter) = convert(recording(name), format(48_000, tempo = 1.0), skip)
            assertEquals(name, seconds, converter.seconds(), 0.05)
            val heard = Sound(to)
            assertEquals(name, seconds, heard.seconds, 0.1)
            val found = heard.channels[0].clicks(0.1)
            assertEquals("$name: $found", clicks.size, found.size)
            // The decoder can give the silence at the start too, 46 ms.
            assertArrayEquals("$name: $found", clicks.toDoubleArray(), found.toDoubleArray(), 0.06)
        }
        // The third second is out, with the click at its start.
        heard("clicks-cut.m4a", 5.0, listOf(0.0, 3.0, 4.99))
        heard("clicks-cut.m4a", 2.5, listOf(0.5, 2.49), skip = 2.5)
        // From the fourth second on, for 2.5 seconds.
        heard("clicks-trimmed.m4a", 2.5, listOf(1.0))
        heard("clicks-trimmed.m4a", 2.0, listOf(0.5), skip = 0.5)
    }

    @Test fun theStartIsLeftOutAndTheTempoIsChanged() {
        for (tempo in listOf(0.5, 0.8, 1.25, 2.0)) {
            val (to, converter) = convert(recording("clicks.wav"), format(tempo = tempo), skip = 1.0)
            assertEquals(5 / tempo, converter.seconds(), 0.001)
            assertEquals(null, converter.copySize())
            val heard = Sound(to)
            assertEquals(5 / tempo, heard.seconds, 0.1)
            // At half the speed a click can be heard twice.
            heard.channels[0].assertClicks("$tempo", listOf(1 / tempo, 3 / tempo, 4.99 / tempo), most = 0.06, apart = 0.2)
        }
    }

    @Test fun thePitchStays() {
        val from = wav(44_100, 1, 4) { _, second -> sin(second * 440 * 2 * Math.PI) * 0.5 }
        val heard = Sound(convert(from, format(tempo = 1.5)).first).channels[0]
        val second = heard.samples.copyOfRange(heard.rate / 2, heard.rate * 3 / 2)
        assertEquals(440.0, (1 until second.size).count { second[it - 1] < 0 && second[it] >= 0 }.toDouble(), 8.0)
    }

    @Test fun everyBitRateCanBeMade() {
        for (rate in listOf(22_050, 44_100, 96_000)) {
            val random = java.util.Random(1)
            val from = wav(rate, 2, 4) { _, _ -> random.nextDouble() * 0.6 - 0.3 }
            for (bitRate in listOf(32_000, 48_000, 64_000, 96_000, 128_000, 192_000)) for (isStereo in listOf(true, false)) {
                val (to, _) = convert(from, format(bitRate, isStereo))
                // No packet can hold more.
                val most = if (rate == 22_050 && !isStereo) 132_300 else 1_000_000
                val made = to.length() * 8 / 4.0
                assertEquals("$rate, $bitRate, stereo: $isStereo: $made", 1.0, made / minOf(bitRate, most), 0.25)
                assertEquals(4.0, Sound(to).seconds, 0.1)
            }
        }
    }

    @Test fun whatFitsIsCopied() {
        val fitting = recording("clicks-mono.m4a")
        val conversion = Conversion(0.0, format())
        val copy = RecordingFile(fitting, File(folder, "copy.m4a"), conversion)
        assertEquals(fitting.length().toULong(), copy.copySize())
        copy.cancel()
        fun isCopied(from: File, format: RecordingFormat, skip: Double = 0.0) =
            convert(from, format, skip).first.readBytes().contentEquals(from.readBytes())
        // One of another program, and one of ours, full of sound.
        val noise = java.util.Random(1)
        for (mono in listOf(recording("clicks-mono.m4a"), convert(wav(44_100, 1, 20) { _, _ -> noise.nextDouble() - 0.5 }, format()).first)) {
            assertTrue(isCopied(mono, format()))
            // It would only lose.
            assertTrue(isCopied(mono, format(128_000, isStereo = true)))
            assertFalse(isCopied(mono, format(), skip = 1.0))
            assertFalse(isCopied(mono, format(tempo = 1.1)))
        }
        assertFalse(isCopied(convert(wav(44_100, 1, 20) { _, _ -> noise.nextDouble() - 0.5 }, format(96_000)).first, format()))
        // HE-AAC and two channels are no AAC-LC in mono, though small enough.
        // Nor one that leaves out its third second, which another track in front does not.
        // Nor one with a second recording: a player can choose the other.
        for (name in listOf("clicks-he.m4a", "clicks.m4a", "clicks-cut.m4a", "clicks-trimmed.m4a", "clicks-two.m4a")) assertFalse(name, isCopied(recording(name), format(192_000)))
    }

    @Test fun aLongRecordingComesInPiecesAndCanBeGivenUp() {
        val from = wav(44_100, 1, 300) { _, second -> sin(second * 1_000) * 0.1 }
        val converter = RecordingFile(from, File(folder, "long.m4a"), Conversion(0.0, format(tempo = 1.2)))
        var last = 0.0
        repeat(3) {
            val start = SystemClock.elapsedRealtime()
            val done = converter.step()!!
            assertTrue(SystemClock.elapsedRealtime() - start < 1_000)
            assertTrue("$done after $last", done > last && done < 1)
            last = done
        }
        converter.cancel()
    }

    @Test fun whatCannotBeConvertedSaysWhy() {
        val text = File(folder, "a.mp3").apply { writeText("no sound") }
        assertThrows(EncoderException::class.java) { convert(text, format()) }
        assertThrows(EncoderException::class.java) { convert(recording("clicks.mp3"), format(), skip = 6.2) }
    }

    private fun format(bitRate: Int = 64_000, isStereo: Boolean = false, tempo: Double = 1.0) = RecordingFormat(tempo, bitRate.toUInt(), isStereo)

    private fun convert(from: File, format: RecordingFormat, skip: Double = 0.0): Pair<File, RecordingConverter> {
        val to = File(folder, "${UUID.randomUUID()}.m4a")
        val converter = SystemTools({ 1uL }) { _, _ -> }.converter(from.path, to.path, Conversion(skip, format))
        while (converter.step() != null) Unit
        return to to converter
    }

    private fun recording(name: String): File {
        if (name == "clicks.wav") return wav(44_100, 2, 6) { channel, second ->
            val click = (if (channel == 0) listOf(0.0, 2.0, 5.99) else listOf(0.0, 4.0, 5.99)).find { second - it in 0.0..0.002 }
            if (click == null) 0.0 else sin((second - click) * 3_000 * 2 * Math.PI) * 0.8
        }
        return File(folder, name).also { file -> instrumentation.context.assets.open(name).use { from -> file.outputStream().use(from::copyTo) } }
    }

    private fun wav(rate: Int, channels: Int, seconds: Int, sound: (Int, Double) -> Double): File {
        val size = rate * seconds * channels * 2
        val bytes = ByteBuffer.allocate(44 + size).order(ByteOrder.LITTLE_ENDIAN)
        bytes.put("RIFF".encodeToByteArray()).putInt(36 + size).put("WAVEfmt ".encodeToByteArray()).putInt(16).putShort(1).putShort(channels.toShort())
        bytes.putInt(rate).putInt(rate * channels * 2).putShort((channels * 2).toShort()).putShort(16).put("data".encodeToByteArray()).putInt(size)
        for (at in 0 until rate * seconds) for (channel in 0 until channels) {
            bytes.putShort((sound(channel, at.toDouble() / rate) * 32767).toInt().toShort())
        }
        return File(folder, "${UUID.randomUUID()}.wav").apply { writeBytes(bytes.array()) }
    }

    private class Channel(val samples: FloatArray, val rate: Int) {
        /** The seconds at which something begins to be heard after silence. */
        fun clicks(apart: Double): List<Double> {
            val found = mutableListOf<Double>()
            var last = Double.NEGATIVE_INFINITY
            for ((at, sample) in samples.withIndex()) if (abs(sample) > 0.15) {
                val second = at.toDouble() / rate
                if (second - last > apart) found += second
                last = second
            }
            return found
        }

        /** As far as the click before: the decoder of the system leaves the silence at the start out, or gives it too, by its version. */
        fun assertClicks(name: String, seconds: List<Double>, most: Double = 0.006, apart: Double = 0.1) {
            val heard = clicks(apart)
            assertEquals("$name: $heard", seconds.size, heard.size)
            assertTrue("$name: $heard", heard[0] - seconds[0] in -most..most + 0.1)
            val late = if (abs(heard[0] - seconds[0]) < most) 0.0 else heard[0] - seconds[0]
            assertArrayEquals("$name: $heard", seconds.toDoubleArray(), heard.map { it - late }.toDoubleArray(), most)
        }
    }

    private class Sound(file: File) {
        val channels: List<Channel>
        val seconds: Double

        init {
            val extractor = MediaExtractor().apply { setDataSource(file.path); selectTrack(0) }
            val format = extractor.getTrackFormat(0)
            seconds = format.getLong(MediaFormat.KEY_DURATION) / 1e6
            val codec = MediaCodec.createDecoderByType(format.getString(MediaFormat.KEY_MIME)!!)
            codec.configure(format, null, null, 0)
            codec.start()
            val info = MediaCodec.BufferInfo()
            val sound = java.io.ByteArrayOutputStream()
            var isOver = false
            while (info.flags and MediaCodec.BUFFER_FLAG_END_OF_STREAM == 0) {
                val index = if (isOver) -1 else codec.dequeueInputBuffer(0)
                if (index >= 0) {
                    val size = extractor.readSampleData(codec.getInputBuffer(index)!!, 0)
                    isOver = size < 0
                    codec.queueInputBuffer(index, 0, maxOf(size, 0), maxOf(extractor.sampleTime, 0), if (isOver) MediaCodec.BUFFER_FLAG_END_OF_STREAM else 0)
                    extractor.advance()
                }
                val out = codec.dequeueOutputBuffer(info, 5_000)
                if (out >= 0) {
                    sound.write(ByteArray(info.size).also { codec.getOutputBuffer(out)!!.get(it) })
                    codec.releaseOutputBuffer(out, false)
                }
            }
            val count = codec.outputFormat.getInteger(MediaFormat.KEY_CHANNEL_COUNT)
            val rate = codec.outputFormat.getInteger(MediaFormat.KEY_SAMPLE_RATE)
            codec.release()
            extractor.release()
            val samples = ByteBuffer.wrap(sound.toByteArray()).order(ByteOrder.nativeOrder()).asShortBuffer()
            channels = (0 until count).map { channel -> Channel(FloatArray(samples.limit() / count) { samples[it * count + channel] / 32768f }, rate) }
        }
    }
}
