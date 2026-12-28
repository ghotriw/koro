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
import androidx.media3.exoplayer.DefaultRenderersFactory
import androidx.media3.exoplayer.ExoPlayer
import androidx.media3.exoplayer.source.DefaultMediaSourceFactory
import java.io.File
import uniffi.koro.KoroPlayerInterface
import uniffi.koro.PlayerAction
import uniffi.koro.PlayerCommand
import uniffi.koro.SoundReport

/** Does what the core says with the sound, and tells what came of it. A report has the number of the command it is about. */
interface SoundOutput {
    var report: (ULong, SoundReport) -> Unit
    /** Calls back once the core has dealt with all reports so far. */
    var settle: (() -> Unit) -> Unit
    /** `core` is the player that says it, which has the sound of speech. */
    fun carryOut(command: PlayerCommand, core: KoroPlayerInterface)
}

/** Sounds files and speech with Media3, on the main thread. It decides nothing: what sounds, from where and what comes next are
 * commands. */
class SystemSound(private val context: Context, private val isMuted: Boolean = false) : SoundOutput {
    override var report: (ULong, SoundReport) -> Unit = { _, _ -> }
    override var settle: (() -> Unit) -> Unit = {}

    private var loaded: LoadedSound? = null
    private var prepared: PreparedFile? = null
    private val maker = SpeechMaker()
    private val focus = AudioFocus(context)

    override fun carryOut(command: PlayerCommand, core: KoroPlayerInterface) {
        val number = command.number
        when (val action = command.action) {
            is PlayerAction.Load -> {
                loaded?.end()
                val ready = prepared?.takeIf { it.number == action.prepared }
                if (ready != null) prepared = null
                val player = ready?.take() ?: playerOf(action.file)
                if (action.start > 0) player.seekTo(milliseconds(action.start))
                loaded = LoadedSound(number, player, action.rate, action.plays, null, this)
            }
            is PlayerAction.Speak -> {
                loaded?.end()
                val speech = SpeechSource { from, count -> core.take(number, from, count) }
                val player = newPlayer(EarlySound(context)).apply { setMediaSource(speech) }
                loaded = LoadedSound(number, player, action.rate, action.plays, speech, this)
            }
            PlayerAction.Make -> maker.make(core, number) { report(number, it) }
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
    private fun playerOf(file: String) = newPlayer().apply {
        setMediaItem(MediaItem.fromUri(File(file).toUri()))
        prepare()
    }

    @OptIn(UnstableApi::class)
    private fun newPlayer(renderers: DefaultRenderersFactory = DefaultRenderersFactory(context)): ExoPlayer {
        val player = ExoPlayer.Builder(context, renderers).setMediaSourceFactory(DefaultMediaSourceFactory(context, exactFormats)).build()
        val speech = AudioAttributes.Builder().setUsage(C.USAGE_MEDIA).setContentType(C.AUDIO_CONTENT_TYPE_SPEECH).build()
        // The focus is for the core to decide on, and not for the player too.
        player.setAudioAttributes(speech, false)
        if (isMuted) player.volume = 0f
        return player
    }
}

private fun milliseconds(seconds: Double) = Math.round(seconds * 1000)

/** What is loaded: a file, or `speech`. After `end` it says nothing any more. */
@OptIn(UnstableApi::class)
private class LoadedSound(
    private val number: ULong,
    private val player: ExoPlayer,
    rate: Double,
    plays: Boolean,
    private val speech: SpeechSource?,
    private val output: SoundOutput,
) : Player.Listener {
    var plays = plays
        set(value) {
            field = value
            if (isOver) return
            letPlay()
            tell()
        }

    private var isLoaded = false
    /** The number of the last seek, until it is done. */
    private var seeking: ULong? = null
    private var hasEnded = false
    /** All there was of the speech is played, and that is told. */
    private var isDry = false
    /** Where it began to sound and where it was at the last tick, in milliseconds. None at first, and after a seek or a pause. */
    private var began: Long? = null
    private var heard = -1L
    /** For how many ticks it has stood there. */
    private var stood = 0
    /** Nothing is said, and the player is let go. */
    private var isOver = false
    private val clock = Handler(Looper.getMainLooper())
    private val ticker = Runnable(::tick)

    init {
        player.addListener(this)
        setRate(rate)
        letPlay()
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

    private fun report(number: ULong, report: SoundReport) = output.report(number, report)

    fun setRate(rate: Double) { if (!isOver) player.setPlaybackSpeed(rate.toFloat()) }

    private fun letPlay() {
        player.playWhenReady = plays
        began = null
        if (speech == null) return
        // A pause drops the group of sentences that is not whole, and it is made again. So the player must not keep some of it.
        // Stopped it knows its place, and also looks for sound no more.
        if (plays) player.prepare() else player.stop()
    }

    fun seek(seconds: Double, plays: Boolean, number: ULong) {
        if (isOver) return
        hasEnded = false
        isDry = false
        began = null
        speech?.isDry = false
        // From here on it is not ready until it is there, also when another seek was open.
        player.seekTo(milliseconds(seconds))
        if (speech != null && isLoaded) {
            // Of samples there is no "between", and paused it is never ready.
            report(number, SoundReport.Sought)
        } else {
            seeking = number
        }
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
        if (state == Player.STATE_READY || state == Player.STATE_ENDED) {
            if (!isLoaded) {
                isLoaded = true
                report(number, SoundReport.Loaded(player.duration.takeIf { it != C.TIME_UNSET }?.let { it / 1000.0 }))
            }
            seeking?.let { report(it, SoundReport.Sought) }
            seeking = null
        }
        // At the end it stays there: it is told when the sound comes to it, not when paused sound was brought there.
        if (state == Player.STATE_ENDED && plays && !hasEnded) {
            hasEnded = true
            report(number, SoundReport.Ended)
        }
        val canRunDry = speech != null && isLoaded && state == Player.STATE_BUFFERING
        if (plays && (state == Player.STATE_READY || canRunDry)) clock.postDelayed(ticker, 50)
    }

    private fun tick() {
        val isReady = player.playbackState == Player.STATE_READY
        val now = player.currentPosition
        stood = if (now == heard) stood + 1 else 0
        heard = now
        if (isReady) {
            if (began == null) {
                began = now
                stood = 0
            }
            report(number, SoundReport.Time(now / 1000.0))
        }
        if (speech != null && !isDry && speech.isDry && hasPlayed(speech, isReady)) {
            isDry = true
            began = null
            report(number, SoundReport.RanDry)
            // Else the player would take itself for ready, and later for stuck. It goes on from what was heard, and only once the
            // core knows: from then on it gives nothing before there is enough, and until then every moment of it would sound alone.
            player.stop()
            output.settle { if (plays && !isOver) player.prepare() }
        } else if (isReady) {
            isDry = false
        }
        tell()
    }

    /** The system keeps the last moments, up to a tenth of a second, until more comes. Its clock also stands before it begins, and
     * for a moment in between, but not for half a second: then it was over before the first tick. */
    private fun hasPlayed(speech: SpeechSource, isReady: Boolean): Boolean {
        val stands = stood > 1
        if (!isReady) return stands
        if (stood > 9) return true
        val left = speech.end - heard
        return began.let { it != null && it < heard } && (left < 50 || stands && left < 200)
    }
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
