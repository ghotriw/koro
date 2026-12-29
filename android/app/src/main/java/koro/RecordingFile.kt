package koro

import android.media.AudioFormat.ENCODING_PCM_16BIT
import android.media.MediaCodec
import android.media.MediaExtractor
import android.media.MediaFormat
import android.os.SystemClock
import androidx.annotation.OptIn
import androidx.media3.common.audio.AudioProcessingPipeline
import androidx.media3.common.audio.AudioProcessor
import androidx.media3.common.audio.AudioProcessor.StreamMetadata
import androidx.media3.common.audio.ChannelMixingAudioProcessor
import androidx.media3.common.audio.ChannelMixingMatrix
import androidx.media3.common.audio.SonicAudioProcessor
import androidx.media3.common.audio.ToInt16PcmAudioProcessor
import androidx.media3.common.util.UnstableApi
import com.google.common.collect.ImmutableList
import java.io.File
import java.io.RandomAccessFile
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.nio.ShortBuffer
import uniffi.koro.Conversion
import uniffi.koro.EncoderException
import uniffi.koro.RecordingConverter
import uniffi.koro.RecordingFormat

/** The rates that the encoder takes. */
private val RATES = setOf(8_000, 11_025, 12_000, 16_000, 22_050, 24_000, 32_000, 44_100, 48_000)

/** A recording of the user that becomes the audio of an entry: without its start, at its tempo, in AAC-LC. One that is so already is copied. */
class RecordingFile(from: File, to: File, conversion: Conversion) : RecordingConverter {
    private val length: Double
    private val work: Steps
    private var copySize: Long? = null

    init {
        val extractor = MediaExtractor()
        try {
            extractor.setDataSource(from.path)
            val formats = (0 until extractor.trackCount).map(extractor::getTrackFormat)
            val track = formats.indexOfFirst { it.mime.startsWith("audio/") }
            if (track < 0) throw EncoderException.Failed("The file has no sound that can be read.")
            val edits = RandomAccessFile(from, "r").use { it.edits() }
            val whole = edits?.parts?.sumOf { it.endInclusive - it.start } ?: (formats[track].number(MediaFormat.KEY_DURATION) / 1e6)
            // Some files do not say how long they are. Then the end of the sound tells it.
            if (whole > 0 && whole <= conversion.skip) throw tooShort(conversion)
            length = (whole - conversion.skip).coerceAtLeast(0.0) / conversion.format.tempo
            // With two recordings the player can choose another one than the aligner.
            val isAlone = formats.count { it.mime.startsWith("audio/") } == 1 && formats.none { it.mime.startsWith("video/") }
            val fits = conversion.skip == 0.0 && conversion.format.tempo == 1.0 && isAlone && edits?.isWhole != false &&
                formats[track].fits(from, whole, conversion.format)
            if (fits) {
                extractor.release()
                copySize = from.length()
                work = Copying(from, to)
            } else {
                extractor.selectTrack(track)
                // The parts count from the first sound in the file. The system would leave out something before.
                if (edits != null) for (key in listOf(MediaFormat.KEY_ENCODER_DELAY, MediaFormat.KEY_ENCODER_PADDING)) formats[track].setInteger(key, 0)
                work = Converting(extractor, formats[track], to, conversion, length, edits?.parts.orEmpty().after(conversion.skip))
            }
        } catch (error: Exception) {
            extractor.release()
            throw error
        }
    }

    override fun seconds() = length
    override fun copySize() = copySize?.toULong()
    override fun step(): Double? = told {
        try {
            work.step()
        } catch (error: Exception) {
            // Nobody calls `cancel` after an error.
            work.close()
            throw error
        }
    }
    override fun cancel() = work.close()
}

private interface Steps {
    /** How much is done; none at the end. */
    fun step(): Double?
    fun close()
}

private class Copying(from: File, to: File) : Steps {
    private val input = from.inputStream().channel
    private val output = to.outputStream().channel

    override fun step(): Double? {
        input.position(input.position() + output.transferFrom(input, input.position(), 8L shl 20))
        if (input.position() < input.size()) return input.position().toDouble() / input.size()
        close()
        return null
    }

    override fun close() {
        input.close()
        output.close()
    }
}

@OptIn(UnstableApi::class)
private class Converting(
    private val extractor: MediaExtractor,
    format: MediaFormat,
    private val to: File,
    private val conversion: Conversion,
    private val length: Double,
    /** What of the sound is heard, in seconds of it. */
    private val parts: List<ClosedRange<Double>>,
) : Steps {
    private val decoder = MediaCodec.createDecoderByType(format.mime)
    private val info = MediaCodec.BufferInfo()
    private var isRead = false
    /** What the decoder gives. It says so before the first sound, and can say it anew. */
    private var sound: AudioProcessor.AudioFormat? = null
    private var isNew = true
    private var pipeline: AudioProcessingPipeline? = null
    private var file: AacFile? = null
    private var rate = 0
    /** Sound for the encoder. Each call of it takes a phone milliseconds, so it gets much at once. */
    private val waiting = ShortBuffer.allocate(1 shl 16)
    /** Seconds the decoder gave. */
    private var given = 0.0

    init {
        try {
            decoder.configure(format, null, null, 0)
            decoder.start()
        } catch (error: RuntimeException) {
            decoder.release()
            throw error
        }
    }

    override fun step(): Double? {
        val until = SystemClock.elapsedRealtime() + 300
        while (SystemClock.elapsedRealtime() < until) {
            while (read()) Unit
            if (!write()) continue
            endPipeline()
            if (file != null) addWaiting()
            val file = file
            if (file == null || file.fed == 0L) throw tooShort(conversion)
            this.file = null
            closeSource()
            file.finish()
            return null
        }
        val done = (file?.fed ?: 0) / rate.coerceAtLeast(1).toDouble()
        return if (length > 0) (done / length).coerceAtMost(1.0) else 0.0
    }

    /** False when the decoder takes no more for now. */
    private fun read(): Boolean {
        val index = if (isRead) -1 else decoder.dequeueInputBuffer(0)
        if (index < 0) return false
        val size = extractor.readSampleData(decoder.getInputBuffer(index)!!, 0)
        isRead = size < 0
        decoder.queueInputBuffer(index, 0, maxOf(size, 0), maxOf(extractor.sampleTime, 0), if (isRead) MediaCodec.BUFFER_FLAG_END_OF_STREAM else 0)
        extractor.advance()
        return true
    }

    /** True once the last sound was written. */
    private fun write(): Boolean {
        val index = decoder.dequeueOutputBuffer(info, 10_000)
        if (index == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED) isNew = true
        if (index < 0) return false
        if (info.size > 0) {
            if (isNew) begin(formatOf(decoder.getOutputFormat(index)))
            val format = sound!!
            val piece = decoder.getOutputBuffer(index)!!.order(ByteOrder.nativeOrder())
            val (first, count) = piece.position() to piece.remaining() / format.bytesPerFrame
            for (part in parts) {
                fun at(second: Double) = Math.round((second - given) * format.sampleRate).coerceIn(0, count.toLong()).toInt() * format.bytesPerFrame
                if (at(part.start) < at(part.endInclusive)) {
                    piece.limit(first + at(part.endInclusive)).position(first + at(part.start))
                    take(piece)
                }
            }
            given += count.toDouble() / format.sampleRate
        }
        decoder.releaseOutputBuffer(index, false)
        return info.flags and MediaCodec.BUFFER_FLAG_END_OF_STREAM != 0
    }

    private fun take(piece: ByteBuffer) {
        val pipeline = pipeline!!
        if (pipeline.isOperational) while (piece.hasRemaining()) {
            pipeline.queueInput(piece)
            drain(pipeline)
        } else add(piece)
    }

    private fun formatOf(format: MediaFormat) = AudioProcessor.AudioFormat(
        format.getInteger(MediaFormat.KEY_SAMPLE_RATE), format.getInteger(MediaFormat.KEY_CHANNEL_COUNT),
        format.getInteger(MediaFormat.KEY_PCM_ENCODING, ENCODING_PCM_16BIT),
    )

    /** What comes from here on is of this format. The file keeps that of its start. */
    private fun begin(format: AudioProcessor.AudioFormat) {
        isNew = false
        if (format == sound) return
        endPipeline()
        sound = format
        val file = file
        val channels = file?.channels ?: minOf(format.channelCount, if (conversion.format.isStereo) 2 else 1)
        if (file == null) {
            rate = if (format.sampleRate in RATES) format.sampleRate else 48_000
            // More bits than a packet can hold.
            val bitRate = minOf(conversion.format.bitRate.toInt(), 6 * rate * channels)
            this.file = AacFile(to, rate, channels, bitRate)
        }
        val mixer = ChannelMixingAudioProcessor()
        for (count in 1..6) mixer.putChannelMixingMatrix(
            if (count <= 2) ChannelMixingMatrix.createForConstantGain(count, channels) else ChannelMixingMatrix.createForConstantPower(count, channels),
        )
        val tempo = SonicAudioProcessor().apply {
            setSpeed(conversion.format.tempo.toFloat())
            setOutputSampleRateHz(rate)
        }
        pipeline = AudioProcessingPipeline(ImmutableList.of(ToInt16PcmAudioProcessor(), mixer, tempo)).apply {
            configure(format)
            flush(StreamMetadata.DEFAULT)
        }
    }

    private fun endPipeline() {
        val pipeline = pipeline ?: return
        if (!pipeline.isOperational) return
        pipeline.queueEndOfStream()
        while (!pipeline.isEnded) drain(pipeline)
    }

    private fun drain(pipeline: AudioProcessingPipeline) {
        while (true) {
            val piece = pipeline.output
            if (!piece.hasRemaining()) return
            add(piece)
        }
    }

    private fun add(piece: ByteBuffer) {
        val sound = piece.order(ByteOrder.nativeOrder()).asShortBuffer()
        piece.position(piece.limit())
        if (sound.remaining() > waiting.remaining()) addWaiting()
        if (sound.remaining() > waiting.remaining()) file!!.append(sound) else waiting.put(sound)
    }

    private fun addWaiting() {
        waiting.flip()
        file!!.append(waiting)
        waiting.clear()
    }

    private fun closeSource() {
        decoder.release()
        extractor.release()
    }

    override fun close() {
        closeSource()
        file?.cancel()
    }
}

private fun tooShort(conversion: Conversion) =
    EncoderException.Failed("The recording ends before the ${conversion.skip} seconds that are left out at its start.")

private val MediaFormat.mime get() = getString(MediaFormat.KEY_MIME).orEmpty()

private fun MediaFormat.number(key: String): Long = getNumber(key, 0).toLong()

/** Fewer bits or channels than wanted are no reason to encode it: it would only lose. */
private fun MediaFormat.fits(file: File, seconds: Double, wanted: RecordingFormat): Boolean {
    if (mime != MediaFormat.MIMETYPE_AUDIO_AAC || seconds <= 0 || !isLc) return false
    if (number(MediaFormat.KEY_CHANNEL_COUNT) > if (wanted.isStereo) 2 else 1) return false
    // What the file says of itself, or else its size, with its index and pictures.
    val said = number(MediaFormat.KEY_BIT_RATE)
    val all = file.length() * 8 / seconds
    if ((if (said > 0) minOf(said.toDouble(), all) else all) >= wanted.bitRate.toDouble() + 1_000) return false
    // In an MP4 file.
    return RandomAccessFile(file, "r").use { bytes -> bytes.boxes().map { it.name }.containsAll(listOf("ftyp", "moov")) }
}

/** What of the sound of an MP4 file is heard, in seconds of it. */
private class Edits(val parts: List<ClosedRange<Double>>, val isWhole: Boolean)

/**
 * What the file says of that (ISO 14496-12, `elst`): what the user cut out is still in it, and the system plays it. Nearly all files have one
 * part, which leaves out the silence of the encoder. None when the file says nothing.
 */
private fun RandomAccessFile.edits(): Edits? {
    fun Box?.inside(name: String) = boxes(this).find { it.name == name }
    fun Box.int(at: Int): Int { seek(start + at); return readInt() }
    /** The version of a box says how long its numbers are. */
    fun Box.isLong() = int(8) ushr 24 == 1
    fun number(isLong: Boolean) = if (isLong) readLong() else Integer.toUnsignedLong(readInt())
    fun Box.scale() = int(if (isLong()) 28 else 20).toDouble()
    if (null.inside("ftyp") == null) return null
    val movie = null.inside("moov") ?: return null
    val media = boxes(movie).filter { it.name == "trak" }.map { it to it.inside("mdia") }
    val (track, sound) = media.find { (_, media) -> media.inside("hdlr")?.int(16) == 0x736f756e /* soun */ } ?: return null
    val list = track.inside("edts")?.inside("elst") ?: return null
    val header = sound.inside("mdhd") ?: return null
    val (whole, own) = (movie.inside("mvhd") ?: return null).scale() to header.scale()
    val length = header.isLong().let { header.int(if (it) 28 else 20); number(it) } / own
    val isLong = list.isLong()
    val parts = List(list.int(12)) { at ->
        seek(list.start + 16 + at * if (isLong) 20L else 12L)
        val long = number(isLong) / whole
        val from = if (isLong) readLong() else readInt().toLong()
        // Silence, before the sound begins, is at -1. The words are looked for without it. A length of 0 is all that follows.
        if (from < 0) null else from / own..if (long > 0) from / own + long else length
    }.filterNotNull()
    if (parts.isEmpty()) return null
    if (parts.zipWithNext().any { (one, next) -> next.start < one.endInclusive - 0.001 }) {
        throw EncoderException.Failed("The recording is put together in another order than its sound has in the file.")
    }
    return Edits(parts, isWhole = parts.size == 1 && parts[0].start < 0.2 && parts[0].endInclusive > length - 0.2)
}

/** Without so many seconds of its start. No parts are all the sound. */
private fun List<ClosedRange<Double>>.after(skip: Double): List<ClosedRange<Double>> {
    if (isEmpty()) return listOf(skip..Double.MAX_VALUE)
    var left = skip
    return mapNotNull { part ->
        val out = minOf(left, part.endInclusive - part.start)
        left -= out
        if (part.start + out < part.endInclusive) part.start + out..part.endInclusive else null
    }
}

/** HE-AAC is LC with something added (ISO 14496-3), either as another type in front or announced behind. */
private val MediaFormat.isLc: Boolean
    get() {
        val config = getByteBuffer("csd-0")?.duplicate() ?: return false
        val bits = ByteArray(config.remaining()).also(config::get).joinToString("") { (it.toInt() and 0xff).toString(2).padStart(8, '0') }
        return bits.startsWith("00010") && (bits.length < 33 || bits.substring(16, 27) != "01010110111" || bits[32] == '0')
    }
