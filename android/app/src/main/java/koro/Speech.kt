package koro

import android.content.Context
import android.os.Handler
import android.os.Looper
import androidx.annotation.OptIn
import androidx.media3.common.C
import androidx.media3.common.Format
import androidx.media3.common.MediaItem
import androidx.media3.common.MimeTypes
import androidx.media3.common.TrackGroup
import androidx.media3.common.util.UnstableApi
import androidx.media3.common.util.Util
import androidx.media3.datasource.TransferListener
import androidx.media3.decoder.DecoderInputBuffer
import androidx.media3.exoplayer.DefaultRenderersFactory
import androidx.media3.exoplayer.FormatHolder
import androidx.media3.exoplayer.LoadingInfo
import androidx.media3.exoplayer.SeekParameters
import androidx.media3.exoplayer.audio.AudioSink
import androidx.media3.exoplayer.audio.DefaultAudioSink
import androidx.media3.exoplayer.audio.DefaultAudioTrackProvider
import androidx.media3.exoplayer.source.BaseMediaSource
import androidx.media3.exoplayer.source.MediaPeriod
import androidx.media3.exoplayer.source.MediaSource
import androidx.media3.exoplayer.source.SampleStream
import androidx.media3.exoplayer.source.SinglePeriodTimeline
import androidx.media3.exoplayer.source.TrackGroupArray
import androidx.media3.exoplayer.trackselection.ExoTrackSelection
import androidx.media3.exoplayer.upstream.Allocator
import java.util.concurrent.Executors
import uniffi.koro.KoroPlayerInterface
import uniffi.koro.SoundReport
import uniffi.koro.SpeechSound

/**
 * Speech for Media3 while it is made. The core has the sound, and `take` never waits, so nothing is loaded and nothing is kept
 * here. Its time counts from the first sample of the `Speak`. All of it but `isDry` and `end` is on the thread of the player.
 */
@OptIn(UnstableApi::class)
class SpeechSource(private val take: (from: ULong?, count: UInt) -> SpeechSound) : BaseMediaSource() {
    /** What comes next is not made yet. */
    @Volatile var isDry = false
    /** The end of what was taken last, in milliseconds. */
    @Volatile var end = 0L
        private set
    private var looks: Handler? = null

    override fun getMediaItem(): MediaItem = MediaItem.EMPTY
    override fun maybeThrowSourceInfoRefreshError() = Unit

    override fun prepareSourceInternal(listener: TransferListener?) {
        looks = Handler(Looper.myLooper()!!)
        findStart()
    }

    /** The core knows where the user is once there is sound for it, and the player begins there if it was sent nowhere else. */
    private fun findStart() {
        val start = when (val sound = take(null, 1u)) {
            is SpeechSound.Samples -> sound.start
            SpeechSound.End -> 0uL
            SpeechSound.NotYet -> {
                isDry = true
                looks?.postDelayed(::findStart, 10)
                return
            }
        }
        isDry = false
        val unknown = C.TIME_UNSET
        refreshSourceInfo(
            SinglePeriodTimeline(
                unknown, unknown, unknown, unknown, unknown, 0, microseconds(start), true, false, false, null, mediaItem, null))
    }

    override fun releaseSourceInternal() { looks?.removeCallbacksAndMessages(null) }

    override fun createPeriod(id: MediaSource.MediaPeriodId, allocator: Allocator, startPositionUs: Long): MediaPeriod = Period()
    override fun releasePeriod(period: MediaPeriod) = Unit

    private inner class Period : MediaPeriod, SampleStream {
        private val tracks = TrackGroupArray(TrackGroup(format))
        /** The sample to go on with. */
        private var next = 0uL
        /** What was taken from there, and not read yet. */
        private var taken: SpeechSound.Samples? = null
        private var isOver = false
        private var hasFormat = false

        override fun prepare(callback: MediaPeriod.Callback, positionUs: Long) {
            seekToUs(positionUs)
            callback.onPrepared(this)
        }

        override fun maybeThrowPrepareError() = Unit
        override fun getTrackGroups() = tracks

        override fun selectTracks(
            selections: Array<out ExoTrackSelection?>, mayRetain: BooleanArray, streams: Array<SampleStream?>, areReset: BooleanArray,
            positionUs: Long,
        ): Long {
            for (index in selections.indices) {
                if (selections[index] == null || !mayRetain[index]) streams[index] = null
                if (selections[index] == null || streams[index] != null) continue
                streams[index] = this
                areReset[index] = true
                hasFormat = false
            }
            return seekToUs(positionUs)
        }

        override fun seekToUs(positionUs: Long): Long {
            // Never the one before: the player would drop it with what it was read with.
            next = Util.ceilDivide(positionUs * SAMPLES_PER_SECOND, C.MICROS_PER_SECOND).toULong()
            taken = null
            isOver = false
            return positionUs
        }

        override fun getAdjustedSeekPositionUs(positionUs: Long, parameters: SeekParameters) = positionUs
        override fun readDiscontinuity() = C.TIME_UNSET
        override fun discardBuffer(positionUs: Long, toKeyframe: Boolean) = Unit

        override fun getBufferedPositionUs() = microseconds(next)
        /** Nothing is loaded, or the player would wait for more than it needs to begin. */
        override fun getNextLoadPositionUs() = C.TIME_END_OF_SOURCE
        override fun continueLoading(info: LoadingInfo) = false
        override fun isLoading() = false
        override fun reevaluateBuffer(positionUs: Long) = Unit

        // The stream.

        override fun isReady(): Boolean {
            if (taken != null || isOver) return true
            when (val sound = take(next, SAMPLES_AT_ONCE)) {
                is SpeechSound.Samples -> taken = sound
                SpeechSound.End -> isOver = true
                SpeechSound.NotYet -> {}
            }
            // Not to be read again here: a seek changes it on the main thread.
            val isReady = taken != null || isOver
            isDry = !isReady
            return isReady
        }

        override fun maybeThrowError() = Unit

        override fun readData(holder: FormatHolder, buffer: DecoderInputBuffer, flags: Int): Int {
            if (!hasFormat || flags and SampleStream.FLAG_REQUIRE_FORMAT != 0) {
                holder.format = format
                hasFormat = true
                return C.RESULT_FORMAT_READ
            }
            if (!isReady()) return C.RESULT_NOTHING_READ
            val sound = taken
            if (sound == null) {
                buffer.addFlag(C.BUFFER_FLAG_END_OF_STREAM)
                return C.RESULT_BUFFER_READ
            }
            buffer.addFlag(C.BUFFER_FLAG_KEY_FRAME)
            buffer.timeUs = microseconds(sound.start)
            if (flags and SampleStream.FLAG_OMIT_SAMPLE_DATA == 0) {
                buffer.ensureSpaceForWrite(sound.samples.size)
                buffer.data!!.put(sound.samples)
            }
            if (flags and SampleStream.FLAG_PEEK == 0) {
                next = sound.start + (sound.samples.size / BYTES_PER_SAMPLE).toUInt()
                end = next.toLong() * 1000 / SAMPLES_PER_SECOND
                taken = null
            }
            return C.RESULT_BUFFER_READ
        }

        override fun skipData(positionUs: Long) = 0
    }

    private companion object {
        const val SAMPLES_PER_SECOND = 24_000L
        const val BYTES_PER_SAMPLE = 4
        const val SAMPLES_AT_ONCE = 2_400u
        val format: Format = Format.Builder().setSampleMimeType(MimeTypes.AUDIO_RAW).setPcmEncoding(C.ENCODING_PCM_FLOAT)
            .setChannelCount(1).setSampleRate(SAMPLES_PER_SECOND.toInt()).build()

        fun microseconds(sample: ULong) = sample.toLong() * C.MICROS_PER_SECOND / SAMPLES_PER_SECOND
    }
}

/**
 * The parts of a player that begins with the first sound there is. By itself the system waits until its buffer is full, which is
 * up to half a second that a slow phone has to make first. The new `AudioOutputProvider` of Media3 cannot say that yet.
 */
@Suppress("DEPRECATION")
@OptIn(UnstableApi::class)
class EarlySound(context: Context) : DefaultRenderersFactory(context) {
    override fun buildAudioSink(context: Context, enableFloat: Boolean, enableParameters: Boolean): AudioSink =
        DefaultAudioSink.Builder(context).setAudioTrackProvider { config, attributes, session, of ->
            DefaultAudioTrackProvider().getAudioTrack(config, attributes, session, of)
                .apply { setStartThresholdInFrames(1) }
        }.build()
}

/** Lets the core make speech, on a thread for that alone. The model is freed `idle` milliseconds after it was used. */
class SpeechMaker(private val idle: Long = 60_000) {
    private val calls = Executors.newSingleThreadExecutor { Thread(it, "Speech") }
    private val main = Handler(Looper.getMainLooper())
    /** How often it was asked for speech. */
    private var asked = 0

    fun make(core: KoroPlayerInterface, number: ULong, report: (SoundReport) -> Unit) {
        asked += 1
        // It can be asked again before it hears that this one is done.
        val then = asked
        calls.execute {
            val made = try {
                core.make(number)
                SoundReport.Made
            } catch (error: Exception) {
                android.util.Log.w("Koro", "Speech was not made", error)
                SoundReport.MakeFailed
            }
            main.post {
                report(made)
                freeLater(core, then)
            }
        }
    }

    /** The core keeps it while speech is wanted, and is asked again. */
    private fun freeLater(core: KoroPlayerInterface, then: Int) {
        main.postDelayed({
            if (asked == then) calls.execute {
                if (!core.unloadModel()) main.post { if (asked == then) freeLater(core, then) }
            }
        }, idle)
    }
}
