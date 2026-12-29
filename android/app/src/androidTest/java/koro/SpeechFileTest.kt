package koro

import android.media.MediaCodec
import android.media.MediaExtractor
import android.media.MediaFormat
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import java.io.File
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.util.UUID
import kotlin.math.sin
import org.junit.Assert.assertEquals
import org.junit.Assert.assertThrows
import org.junit.Test
import org.junit.runner.RunWith
import uniffi.koro.EncoderException

/** The encoder of the phone, and what the file says of it. That the players of both systems hear it so was measured with the probe (docs/phase-4.md). */
@RunWith(AndroidJUnit4::class)
class SpeechFileTest {
    private val folder = File(InstrumentationRegistry.getInstrumentation().targetContext.cacheDir, UUID.randomUUID().toString()).apply { mkdirs() }

    @Test fun theFileSaysHowMuchSilenceIsFirst() {
        val clicks = listOf(2_000, 40_000, 99_900)
        val samples = FloatArray(100_000)
        for (click in clicks) for (at in 0 until 40) samples[click + at] = (sin(at * 0.8) * 0.8).toFloat()
        val file = File(folder, "speech.m4a")
        val encoder = SystemTools({ 1uL }) { _, _ -> }.encoder(file.path)
        // As the groups of speech come, one of them empty.
        for ((from, to) in listOf(0 to 31_337, 31_337 to 31_337, 31_337 to 100_000)) {
            val bytes = ByteBuffer.allocate((to - from) * 4).order(ByteOrder.LITTLE_ENDIAN)
            for (at in from until to) bytes.putFloat(samples[at])
            encoder.append(bytes.array())
        }
        encoder.finish()

        val bytes = ByteBuffer.wrap(file.readBytes())
        // Version and flags, the number of edits, then the length of the edit in 1/10000 of a second and where it begins.
        val edit = bytes.after("elst")
        assertEquals(listOf(41_667L, 2048L), listOf(edit.getLong(8), edit.getLong(16)))
        // Version and flags, then what it groups.
        assertEquals("roll", (4 until 8).map { bytes.after("sbgp").get(it).toInt().toChar() }.joinToString(""))

        // The decoder leaves the silence out, or gives it too, by the version of Android. The last click is at the very end.
        val heard = decoded(file)
        val silence = listOf(0, 2048).maxBy { heard.fit(samples, clicks[0], it) }
        for (click in clicks) assertEquals("$click", silence, (silence - 1_000..silence + 50).maxBy { heard.fit(samples, click, it) })
    }

    /** How well the click fits so many samples later. */
    private fun FloatArray.fit(samples: FloatArray, click: Int, later: Int) =
        (0 until 40).sumOf { ((getOrNull(click + later + it) ?: 0f) * samples[click + it]).toDouble() }

    @Test fun aFileThatIsGivenUpAndOneThatCannotBeMade() {
        val tools = SystemTools({ 1uL }) { _, _ -> }
        tools.encoder(File(folder, "a.m4a").path).apply { append(ByteArray(400_000)) }.cancel()
        assertThrows(EncoderException::class.java) { tools.encoder("/nowhere/a.m4a") }
    }

    /** What is in the box after its name. */
    private fun ByteBuffer.after(name: String): ByteBuffer {
        val at = (0 until capacity() - 4).last { start -> name.indices.all { get(start + it) == name[it].code.toByte() } }
        return duplicate().apply { position(at + 4) }.slice()
    }

    private fun decoded(file: File): FloatArray {
        val extractor = MediaExtractor().apply { setDataSource(file.path); selectTrack(0) }
        val format = extractor.getTrackFormat(0)
        val codec = MediaCodec.createDecoderByType(format.getString(MediaFormat.KEY_MIME)!!)
        codec.configure(format, null, null, 0)
        codec.start()
        val info = MediaCodec.BufferInfo()
        val sound = mutableListOf<Float>()
        var isOver = false
        while (info.flags and MediaCodec.BUFFER_FLAG_END_OF_STREAM == 0) {
            val index = if (isOver) -1 else codec.dequeueInputBuffer(10_000)
            if (index >= 0) {
                val size = extractor.readSampleData(codec.getInputBuffer(index)!!, 0)
                isOver = size < 0
                codec.queueInputBuffer(index, 0, maxOf(size, 0), maxOf(extractor.sampleTime, 0), if (isOver) MediaCodec.BUFFER_FLAG_END_OF_STREAM else 0)
                extractor.advance()
            }
            val out = codec.dequeueOutputBuffer(info, 10_000)
            if (out >= 0) {
                val part = codec.getOutputBuffer(out)!!.order(ByteOrder.nativeOrder()).asShortBuffer()
                repeat(info.size / 2) { sound += part.get() / 32768f }
                codec.releaseOutputBuffer(out, false)
            }
        }
        codec.release()
        extractor.release()
        return sound.toFloatArray()
    }
}
