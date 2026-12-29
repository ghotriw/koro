package koro.probe

import android.app.Activity
import android.media.MediaCodec
import android.media.MediaCodecInfo
import android.media.MediaCodecList
import android.media.MediaFormat
import android.os.Bundle
import android.util.Log
import android.view.WindowManager
import androidx.annotation.OptIn
import androidx.media3.common.C
import androidx.media3.common.MediaItem
import androidx.media3.common.PlaybackException
import androidx.media3.common.Player
import androidx.media3.common.audio.AudioProcessor
import androidx.media3.common.util.MediaFormatUtil
import androidx.media3.common.util.UnstableApi
import androidx.media3.exoplayer.DefaultRenderersFactory
import androidx.media3.exoplayer.ExoPlayer
import androidx.media3.exoplayer.audio.AudioSink
import androidx.media3.exoplayer.audio.DefaultAudioSink
import androidx.media3.exoplayer.audio.TeeAudioProcessor
import androidx.media3.muxer.BufferInfo
import androidx.media3.muxer.Mp4Muxer
import androidx.media3.muxer.SeekableMuxerOutput
import java.io.File
import java.io.FileOutputStream
import java.io.RandomAccessFile
import java.nio.ByteBuffer
import java.nio.ByteOrder
import kotlin.concurrent.thread

private const val RATE = 24_000

/**
 * Encodes `speech.f32` as it comes from the engine, with a pause of `pause` seconds in the middle, and then lets the player of the
 * app play the file: `heard.s16` is what it gives to the system, to compare with what went in. `play` plays another file instead.
 */
class EncoderActivity : Activity() {
    override fun onCreate(state: Bundle?) {
        super.onCreate(state)
        window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
        val folder = getExternalFilesDir(null)!!
        val pause = intent.getIntExtra("pause", 0)
        val type = intent.getStringExtra("type") ?: MediaFormat.MIMETYPE_AUDIO_AAC
        val delay = intent.getIntExtra("delay", DELAY.toInt()).toLong()
        val given = intent.getStringExtra("play")
        thread {
            try {
                val file = given?.let { File(folder, it) } ?: File(folder, "made.m4a").also { encode(folder, it, type, pause, delay) }
                runOnUiThread { play(file, File(folder, "heard.s16")) }
            } catch (error: Throwable) {
                Log.i("KoroProbe", "FAILED $error", error)
            }
        }
    }

    private fun encode(folder: File, file: File, type: String, pause: Int, delay: Long) {
        val bytes = ByteBuffer.wrap(File(folder, "speech.f32").readBytes()).order(ByteOrder.LITTLE_ENDIAN).asFloatBuffer()
        val samples = FloatArray(bytes.remaining()).also { bytes.get(it) }
        val began = System.nanoTime()
        val encoder = Encoder(file, type, delay)
        // Pieces of an odd size, as groups of speech are.
        val piece = 31_337
        val middle = samples.size / 2 / piece
        for ((number, start) in (0 until samples.size step piece).withIndex()) {
            if (number == middle && pause > 0) {
                Log.i("KoroProbe", "pause")
                Thread.sleep(pause * 1000L)
                Log.i("KoroProbe", "go on")
            }
            encoder.append(samples.copyOfRange(start, minOf(start + piece, samples.size)))
        }
        encoder.finish()
        Log.i("KoroProbe", "encoded ${samples.size} samples in ${(System.nanoTime() - began) / 1_000_000} ms, ${file.length()} bytes")
    }

    @OptIn(UnstableApi::class)
    private fun play(file: File, heard: File) {
        val out = FileOutputStream(heard).buffered(1 shl 16)
        val tee = TeeAudioProcessor(object : TeeAudioProcessor.AudioBufferSink {
            override fun flush(rate: Int, channels: Int, encoding: Int) = Unit.also { Log.i("KoroProbe", "heard rate=$rate channels=$channels encoding=$encoding") }
            override fun handleBuffer(buffer: ByteBuffer) { val some = ByteArray(buffer.remaining()); buffer.get(some); out.write(some) }
        })
        val renderers = object : DefaultRenderersFactory(this) {
            override fun buildAudioSink(context: android.content.Context, float: Boolean, params: Boolean): AudioSink =
                DefaultAudioSink.Builder(context).setAudioProcessors(arrayOf<AudioProcessor>(tee)).build()
        }
        val player = ExoPlayer.Builder(this, renderers).build()
        player.volume = 0f
        player.addListener(object : Player.Listener {
            override fun onPlayerError(error: PlaybackException) { Log.i("KoroProbe", "FAILED $error", error) }
            override fun onPlaybackStateChanged(state: Int) {
                if (state == Player.STATE_READY) {
                    val format = player.audioFormat
                    Log.i("KoroProbe", "duration ${player.duration} delay=${format?.encoderDelay} padding=${format?.encoderPadding}")
                }
                if (state == Player.STATE_ENDED) {
                    out.close()
                    Log.i("KoroProbe", "DONE")
                    player.release()
                    finish()
                }
            }
        })
        player.setMediaItem(MediaItem.fromUri(android.net.Uri.fromFile(file)))
        player.prepare()
        player.play()
    }
}

/** The encoder puts this much silence first and tells nobody. */
private const val DELAY = 2048L

/** Takes mono samples of 24 kHz as they come and writes an MP4 file, which says what silence the encoder put first. */
@OptIn(UnstableApi::class)
private class Encoder(private val file: File, private val type: String, delay: Long) {
    private val codec: MediaCodec
    private val muxer = Mp4Muxer.Builder(SeekableMuxerOutput.of(FileOutputStream(file)))
        .setAttemptStreamableOutputEnabled(false).build()
    private val info = MediaCodec.BufferInfo()
    private val early = delay * 1_000_000 / RATE
    private var track = -1
    private var fed = 0L
    private var packets = 0
    /** Where the sound ends; known at the end. */
    private var end = Long.MAX_VALUE

    init {
        val format = MediaFormat.createAudioFormat(type, RATE, 1).apply {
            setInteger(MediaFormat.KEY_BIT_RATE, 64_000)
            if (type == MediaFormat.MIMETYPE_AUDIO_AAC) setInteger(MediaFormat.KEY_AAC_PROFILE, MediaCodecInfo.CodecProfileLevel.AACObjectLC)
        }
        codec = MediaCodec.createByCodecName(MediaCodecList(MediaCodecList.REGULAR_CODECS).findEncoderForFormat(format))
        Log.i("KoroProbe", "encoder ${codec.name}")
        codec.configure(format, null, null, MediaCodec.CONFIGURE_FLAG_ENCODE)
        codec.start()
    }

    fun append(samples: FloatArray) {
        var at = 0
        while (at < samples.size) {
            val index = codec.dequeueInputBuffer(10_000)
            if (index >= 0) {
                val into = codec.getInputBuffer(index)!!.order(ByteOrder.nativeOrder()).asShortBuffer()
                val count = minOf(into.remaining(), samples.size - at)
                for (i in at until at + count) into.put((samples[i] * 32767).coerceIn(-32768f, 32767f).toInt().toShort())
                codec.queueInputBuffer(index, 0, count * 2, fed * 1_000_000 / RATE, 0)
                fed += count
                at += count
            }
            drain(0)
        }
    }

    fun finish() {
        // On Android 15 the last packet that is not full gets lost, and the sound is late by the silence at the start.
        end = fed * 1_000_000 / RATE
        append(FloatArray(4096))
        var index: Int
        do { drain(0); index = codec.dequeueInputBuffer(10_000) } while (index < 0)
        codec.queueInputBuffer(index, 0, 0, fed * 1_000_000 / RATE, MediaCodec.BUFFER_FLAG_END_OF_STREAM)
        while (!drain(10_000)) Unit
        codec.release()
        muxer.writeSampleData(track, ByteBuffer.allocateDirect(0), BufferInfo(end, 0, C.BUFFER_FLAG_END_OF_STREAM))
        muxer.close()
        sayRoll(file, packets.coerceAtMost(((end * RATE / 1_000_000 + DELAY + 1023) / 1024).toInt()))
    }

    /** Whether that was the last one. */
    private fun drain(wait: Long): Boolean {
        while (true) {
            val index = codec.dequeueOutputBuffer(info, wait)
            if (index == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED) {
                Log.i("KoroProbe", "format ${codec.outputFormat}")
                track = muxer.addTrack(MediaFormatUtil.createFormatFromMediaFormat(codec.outputFormat))
            } else if (index >= 0) {
                val isLast = info.flags and MediaCodec.BUFFER_FLAG_END_OF_STREAM != 0
                if (packets < 3 || isLast)
                    Log.i("KoroProbe", "packet $packets size=${info.size} time=${info.presentationTimeUs} flags=${info.flags}")
                val time = info.presentationTimeUs - early
                if (info.size > 0 && info.flags and MediaCodec.BUFFER_FLAG_CODEC_CONFIG == 0) {
                    packets++
                    if (time < end) muxer.writeSampleData(track, codec.getOutputBuffer(index)!!, BufferInfo(time, info.size, C.BUFFER_FLAG_KEY_FRAME))
                }
                codec.releaseOutputBuffer(index, false)
                if (isLast) return true
            } else if (index == MediaCodec.INFO_TRY_AGAIN_LATER) return false
        }
    }
}

/**
 * Says that a packet needs the one before it (`roll`, ISO 14496-12). Without that Apple's systems do not believe the edit list, and
 * leave out 2112 samples more. Media3 does not write it. The index has to be the last box, so that nothing moves.
 */
private fun sayRoll(file: File, packets: Int) = RandomAccessFile(file, "rw").use { all ->
    // Which box holds the next one, down to the table of the packets.
    val sizes = mutableListOf<Pair<Long, Int>>()
    var at = 0L
    for (name in listOf("moov", "trak", "mdia", "minf", "stbl")) {
        while (true) {
            all.seek(at)
            val size = all.readInt()
            val found = ByteArray(4).also { all.readFully(it) }.decodeToString()
            if (found == name) { sizes += at to size; at += 8; break }
            at += if (size == 1) all.readLong() else size.toLong()
        }
    }
    val end = sizes.last().let { (start, size) -> start + size }
    check(sizes.first().let { (start, size) -> start + size } == all.length() && end == all.length()) { "The index is not at the end" }
    val roll = ByteBuffer.allocate(54)
        .putInt(26).put("sgpd".encodeToByteArray()).putInt(1 shl 24).put("roll".encodeToByteArray()).putInt(2).putInt(1).putShort(-1)
        .putInt(28).put("sbgp".encodeToByteArray()).putInt(0).put("roll".encodeToByteArray()).putInt(1).putInt(packets).putInt(1)
    all.seek(end)
    all.write(roll.array())
    for ((start, size) in sizes) { all.seek(start); all.writeInt(size + roll.capacity()) }
}
