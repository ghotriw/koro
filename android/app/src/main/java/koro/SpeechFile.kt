package koro

import android.media.MediaCodec
import android.media.MediaCodecInfo
import android.media.MediaFormat
import androidx.annotation.OptIn
import androidx.media3.common.C
import androidx.media3.common.util.MediaFormatUtil
import androidx.media3.common.util.UnstableApi
import androidx.media3.muxer.BufferInfo
import androidx.media3.muxer.Mp4Muxer
import androidx.media3.muxer.SeekableMuxerOutput
import java.io.File
import java.io.FileOutputStream
import java.io.IOException
import java.io.RandomAccessFile
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.nio.ShortBuffer
import uniffi.koro.Conversion
import uniffi.koro.EncoderException
import uniffi.koro.RecordingConverter
import uniffi.koro.SpeechEncoder
import uniffi.koro.WorkTools

/** Samples of a packet. */
private const val PACKET = 1024
/** The encoder of Android puts this much silence first and tells nobody. */
private const val DELAY = 2048

/** Speech that is being encoded. */
class SpeechFile(file: File) : SpeechEncoder {
    private val file = AacFile(file, 24_000, 1, 48_000)

    override fun append(samples: ByteArray) = told {
        val sound = ByteBuffer.wrap(samples).order(ByteOrder.LITTLE_ENDIAN).asFloatBuffer()
        file.append(ShortBuffer.wrap(ShortArray(sound.remaining()) { (sound.get() * 32767).coerceIn(-32768f, 32767f).toInt().toShort() }))
    }

    override fun finish() = told { file.finish() }

    override fun cancel() = file.cancel()
}

/**
 * Sound that is being encoded into an MP4 file, in AAC-LC. The file says how much silence the encoder put first, so all of it is heard at its
 * time, on Apple's systems too. It bears a rest of minutes, also in the background.
 */
@OptIn(UnstableApi::class)
class AacFile(private val file: File, private val rate: Int, val channels: Int, private val bitRate: Int) {
    private val codec = opened()
    private val output = try {
        FileOutputStream(file)
    } catch (error: IOException) {
        codec.release()
        throw error
    }
    // The index goes to the end, where something can be added to it.
    private val muxer = Mp4Muxer.Builder(SeekableMuxerOutput.of(output)).setAttemptStreamableOutputEnabled(false).build()
    private val info = MediaCodec.BufferInfo()
    private var track = -1
    /** Samples of each channel the encoder has. */
    var fed = 0L
        private set
    /** Packets that are in the file. */
    private var written = 0
    /** Where the sound ends, in samples; known at the end. */
    private var end = Long.MAX_VALUE

    /** Before the file, which nobody would close when it fails. */
    private fun opened(): MediaCodec {
        val format = MediaFormat.createAudioFormat(MediaFormat.MIMETYPE_AUDIO_AAC, rate, channels).apply {
            setInteger(MediaFormat.KEY_BIT_RATE, bitRate)
            setInteger(MediaFormat.KEY_MAX_INPUT_SIZE, 1 shl 16)
            setInteger(MediaFormat.KEY_AAC_PROFILE, MediaCodecInfo.CodecProfileLevel.AACObjectLC)
        }
        // The one of Android, whose silence is known. Every phone has it.
        val codec = MediaCodec.createByCodecName("c2.android.aac.encoder")
        try {
            codec.configure(format, null, null, MediaCodec.CONFIGURE_FLAG_ENCODE)
            codec.start()
            return codec
        } catch (error: RuntimeException) {
            codec.release()
            throw error
        }
    }

    /** All channels of a moment follow each other. */
    fun append(sound: ShortBuffer) {
        while (sound.hasRemaining()) {
            val index = codec.dequeueInputBuffer(10_000)
            if (index >= 0) {
                val into = codec.getInputBuffer(index)!!.order(ByteOrder.nativeOrder()).asShortBuffer()
                val now = minOf(into.remaining() / channels * channels, sound.remaining())
                into.put(sound.duplicate().apply { limit(position() + now) })
                sound.position(sound.position() + now)
                codec.queueInputBuffer(index, 0, now * 2, time(fed), 0)
                fed += now / channels
            }
            write(0)
        }
    }

    fun finish() {
        try {
            end = fed
            // The sound is late by the silence at the start, and on Android 15 the last packet gets lost when it is not full.
            append(ShortBuffer.allocate(2 * DELAY * channels))
            var index: Int
            do {
                write(0)
                index = codec.dequeueInputBuffer(10_000)
            } while (index < 0)
            codec.queueInputBuffer(index, 0, 0, time(fed), MediaCodec.BUFFER_FLAG_END_OF_STREAM)
            while (!write(10_000)) Unit
            muxer.writeSampleData(track, ByteBuffer.allocateDirect(0), BufferInfo(time(end), 0, C.BUFFER_FLAG_END_OF_STREAM))
            muxer.close()
        } finally {
            codec.release()
            output.close()
        }
        sayRoll(file, written)
    }

    fun cancel() {
        codec.release()
        // Nobody wants the file, so its index is not written.
        output.close()
    }

    /** Writes the packets that are ready. Says whether the last one was among them. */
    private fun write(wait: Long): Boolean {
        while (true) {
            val index = codec.dequeueOutputBuffer(info, wait)
            if (index == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED) {
                track = muxer.addTrack(MediaFormatUtil.createFormatFromMediaFormat(codec.outputFormat))
            } else if (index >= 0) {
                val isLast = info.flags and MediaCodec.BUFFER_FLAG_END_OF_STREAM != 0
                if (info.size > 0 && info.flags and MediaCodec.BUFFER_FLAG_CODEC_CONFIG == 0) {
                    // Those before zero are the silence, and the muxer notes it.
                    val start = written.toLong() * PACKET - DELAY
                    if (start < end) {
                        muxer.writeSampleData(track, codec.getOutputBuffer(index)!!, BufferInfo(time(start), info.size, C.BUFFER_FLAG_KEY_FRAME))
                        written += 1
                    }
                }
                codec.releaseOutputBuffer(index, false)
                if (isLast) return true
            } else if (index == MediaCodec.INFO_TRY_AGAIN_LATER) return false
        }
    }

    private fun time(samples: Long) = Math.floorDiv(samples * 1_000_000, rate.toLong())
}

/** The core knows no other error. */
fun <T> told(work: () -> T): T = try {
    work()
} catch (error: EncoderException) {
    throw error
} catch (error: Exception) {
    throw EncoderException.Failed(error.message ?: error.toString())
}

/**
 * Says that a packet needs the one before it (`roll`, ISO 14496-12). Without that Apple's systems do not believe what the file says of the silence
 * at its start, and leave out 88 ms of the speech. Media3 does not write it. The index is the last box, so nothing moves.
 */
private fun sayRoll(file: File, packets: Int) = RandomAccessFile(file, "rw").use { all ->
    // The boxes around the table of the packets, from the outside in.
    val around = listOf("moov", "trak", "mdia", "minf", "stbl").runningFold(null as Box?) { box, name -> all.boxes(box).first { it.name == name } }.filterNotNull()
    // The innermost one ends where the file ends, and so do all around it.
    check(around.all { it.start + it.size == all.length() }) { "The index is not at the end of the file" }
    val roll = ByteBuffer.allocate(54)
        .putInt(26).put("sgpd".encodeToByteArray()).putInt(1 shl 24).put("roll".encodeToByteArray()).putInt(2).putInt(1).putShort(-1)
        .putInt(28).put("sbgp".encodeToByteArray()).putInt(0).put("roll".encodeToByteArray()).putInt(1).putInt(packets).putInt(1)
    all.seek(all.length())
    all.write(roll.array())
    for (box in around) {
        all.seek(box.start)
        all.writeInt(box.size.toInt() + roll.capacity())
    }
}

/** A box of an MP4 file (ISO 14496-12), with its name in front of what it holds. */
class Box(val name: String, val start: Long, val size: Long)

/** The boxes in a box, or those of the file. */
fun RandomAccessFile.boxes(within: Box? = null): List<Box> {
    var at = within?.let { it.start + 8 } ?: 0
    val end = within?.let { it.start + it.size } ?: length()
    return buildList {
        while (at + 8 <= end) {
            seek(at)
            val short = Integer.toUnsignedLong(readInt())
            val name = ByteArray(4).also(::readFully).decodeToString()
            val size = when (short) { 0L -> end - at; 1L -> readLong(); else -> short }
            if (size < 8 || at + size > end) break
            add(Box(name, at, size))
            at += size
        }
    }
}

/** What the jobs of the core need of the system. `show` is told how many percent of an entry are made, on any thread. */
class SystemTools(private val free: () -> ULong, private val show: (String, Int) -> Unit) : WorkTools {
    override fun freeSpace(): ULong? = free()
    override fun encoder(file: String): SpeechEncoder = told { SpeechFile(File(file)) }
    override fun converter(from: String, to: String, conversion: Conversion): RecordingConverter =
        told { RecordingFile(File(from), File(to), conversion) }
    override fun progress(entry: String, percent: UByte) = show(entry, percent.toInt())
}
