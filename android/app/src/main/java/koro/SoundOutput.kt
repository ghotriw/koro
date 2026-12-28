package koro

import android.content.Context
import android.media.AudioFocusRequest
import android.media.AudioManager
import android.os.Handler
import android.os.Looper
import androidx.annotation.OptIn
import androidx.core.net.toUri
import androidx.media3.common.AudioAttributes
import androidx.media3.common.C
import androidx.media3.common.MediaItem
import androidx.media3.common.PlaybackException
import androidx.media3.common.Player
import androidx.media3.common.util.UnstableApi
import androidx.media3.exoplayer.ExoPlayer
import androidx.media3.exoplayer.source.DefaultMediaSourceFactory
import java.io.File
import uniffi.koro.PlayerAction
import uniffi.koro.PlayerCommand
import uniffi.koro.SoundReport

/** Does what the core says with the sound, and tells what came of it. A report has the number of the command it is about. */
interface SoundOutput {
    var report: (ULong, SoundReport) -> Unit
    fun carryOut(command: PlayerCommand)
}

/** Plays files with Media3, on the main thread. It decides nothing: which file, from where and what comes next are commands. */
class FileSound(private val context: Context, private val isMuted: Boolean = false) : SoundOutput {
    override var report: (ULong, SoundReport) -> Unit = { _, _ -> }

    private var loaded: LoadedFile? = null
    private var prepared: PreparedFile? = null
    private val focus = AudioFocus(context)

    override fun carryOut(command: PlayerCommand) {
        val number = command.number
        when (val action = command.action) {
            is PlayerAction.Load -> {
                loaded?.end()
                val ready = prepared?.takeIf { it.number == action.prepared }
                if (ready != null) prepared = null
                val player = ready?.take() ?: playerOf(action.file)
                loaded = LoadedFile(number, player, action.start, action.rate, action.plays) { about, what -> report(about, what) }
            }
            // The app cannot speak yet, and says so. The sound before it ends all the same.
            is PlayerAction.Speak -> {
                loaded?.end()
                loaded = null
                report(number, SoundReport.Failed)
            }
            PlayerAction.Make -> Unit
            PlayerAction.Start -> loaded?.plays = true
            PlayerAction.Stop -> loaded?.plays = false
            is PlayerAction.Seek -> loaded?.seek(action.seconds, action.plays, number)
            is PlayerAction.SetRate -> loaded?.setRate(action.v1)
            PlayerAction.Unload -> {
                loaded?.end()
                loaded = null
            }
            is PlayerAction.Prepare -> {
                prepared?.end()
                prepared = PreparedFile(number, playerOf(action.file)) { report(number, it) }
            }
            PlayerAction.DropPrepared -> {
                prepared?.end()
                prepared = null
            }
            PlayerAction.Activate -> report(number, if (focus.request()) SoundReport.Activated else SoundReport.ActivationFailed)
            PlayerAction.Deactivate -> focus.abandon()
        }
    }

    /** It has begun to read the file. */
    @OptIn(UnstableApi::class)
    private fun playerOf(file: String): ExoPlayer {
        val player = ExoPlayer.Builder(context).setMediaSourceFactory(DefaultMediaSourceFactory(context, exactFormats)).build()
        val speech = AudioAttributes.Builder().setUsage(C.USAGE_MEDIA).setContentType(C.AUDIO_CONTENT_TYPE_SPEECH).build()
        // The focus is for the core to decide on, and not for the player too.
        player.setAudioAttributes(speech, false)
        if (isMuted) player.volume = 0f
        player.setMediaItem(MediaItem.fromUri(File(file).toUri()))
        player.prepare()
        return player
    }
}

/** The file that sounds. After `end` it says nothing any more. */
private class LoadedFile(
    private val number: ULong,
    private val player: ExoPlayer,
    start: Double,
    rate: Double,
    plays: Boolean,
    private val report: (ULong, SoundReport) -> Unit,
) : Player.Listener {
    var plays = plays
        set(value) {
            field = value
            if (isOver) return
            player.playWhenReady = value
            tell()
        }

    private var isLoaded = false
    /** The number of the last seek, until it is done. */
    private var seeking: ULong? = null
    private var hasEnded = false
    /** Nothing is said, and the player is let go. */
    private var isOver = false
    private val clock = Handler(Looper.getMainLooper())
    private val ticker = Runnable(::tick)

    init {
        player.addListener(this)
        setRate(rate)
        if (start > 0) player.seekTo(milliseconds(start))
        player.playWhenReady = plays
        // One that was prepared is ready, and says so no more. Not from inside the command.
        clock.post(::tell)
    }

    fun end() {
        if (isOver) return
        isOver = true
        clock.removeCallbacksAndMessages(null)
        player.removeListener(this)
        player.release()
    }

    fun setRate(rate: Double) { if (!isOver) player.setPlaybackSpeed(rate.toFloat()) }

    fun seek(seconds: Double, plays: Boolean, number: ULong) {
        if (isOver) return
        seeking = number
        hasEnded = false
        // From here on it is not ready until it is there, also when another seek was open.
        player.seekTo(milliseconds(seconds))
        this.plays = plays
    }

    override fun onPlaybackStateChanged(state: Int) = tell()

    override fun onPlayerError(error: PlaybackException) = fail(error)

    private fun fail(error: PlaybackException) {
        android.util.Log.w("Koro", "The audio cannot be played", error)
        end()
        report(number, SoundReport.Failed)
    }

    /** What is new since the last time. */
    private fun tell() {
        clock.removeCallbacks(ticker)
        if (isOver) return
        // It failed before it was taken over.
        player.playerError?.let { return fail(it) }
        val state = player.playbackState
        if (state != Player.STATE_READY && state != Player.STATE_ENDED) return
        if (!isLoaded) {
            isLoaded = true
            report(number, SoundReport.Loaded(player.duration.takeIf { it != C.TIME_UNSET }?.let { it / 1000.0 }))
        }
        seeking?.let { report(it, SoundReport.Sought) }
        seeking = null
        // At the end it stays there: it is told when the sound comes to it, not when paused sound was brought there.
        if (state == Player.STATE_ENDED && plays && !hasEnded) {
            hasEnded = true
            report(number, SoundReport.Ended)
        }
        if (state == Player.STATE_READY && plays) clock.postDelayed(ticker, 50)
    }

    private fun tick() {
        report(number, SoundReport.Time(player.currentPosition / 1000.0))
        clock.postDelayed(ticker, 50)
    }

    private fun milliseconds(seconds: Double) = Math.round(seconds * 1000)
}

/** The next chapter, read ahead of its turn. */
private class PreparedFile(val number: ULong, private val player: ExoPlayer, private val report: (SoundReport) -> Unit) : Player.Listener {
    init { player.addListener(this) }

    override fun onPlaybackStateChanged(state: Int) { if (state == Player.STATE_READY) report(SoundReport.Prepared) }

    override fun onPlayerError(error: PlaybackException) = report(SoundReport.PrepareFailed)

    fun take(): ExoPlayer {
        player.removeListener(this)
        return player
    }

    fun end() {
        player.removeListener(this)
        player.release()
    }
}

/** The right to sound: the system stops others for it. That another app takes it is not heard yet. */
private class AudioFocus(context: Context) {
    private val manager = context.getSystemService(AudioManager::class.java)
    private val attributes = android.media.AudioAttributes.Builder()
        .setUsage(android.media.AudioAttributes.USAGE_MEDIA).setContentType(android.media.AudioAttributes.CONTENT_TYPE_SPEECH).build()
    private val request = AudioFocusRequest.Builder(AudioManager.AUDIOFOCUS_GAIN).setAudioAttributes(attributes).build()
    private val main = Handler(Looper.getMainLooper())

    fun request(): Boolean {
        main.removeCallbacksAndMessages(null)
        return manager.requestAudioFocus(request) == AudioManager.AUDIOFOCUS_REQUEST_GRANTED
    }

    /** A moment later, so that it is not let go between two chapters. */
    fun abandon() {
        main.removeCallbacksAndMessages(null)
        main.postDelayed({ manager.abandonAudioFocusRequest(request) }, 1000)
    }
}
