package koro

import android.content.Context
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
import uniffi.koro.PlayerEvent
import uniffi.koro.SoundReport

/** Does what the core says with the sound, and tells what came of it. A report has the number of the command it is about. */
interface SoundOutput {
    var report: (ULong, SoundReport) -> Unit
    /** Calls back once the core has dealt with all reports so far. */
    var settle: (() -> Unit) -> Unit
    /** Tells what the system does with the sound of all apps: an interruption, or an output that is gone. */
    var happened: (PlayerEvent) -> Unit
    /** The user wants something to sound, also while there is nothing yet: it waits, or the next chapter is on its way. */
    var isWanted: Boolean
    /** `core` is the player that says it, which has the sound of speech. */
    fun carryOut(command: PlayerCommand, core: KoroPlayerInterface)
}

/** Sounds files and speech with Media3, on the main thread. It decides nothing: what sounds, from where and what comes next are
 * commands. */
class SystemSound(
    private val context: Context, private val isMuted: Boolean = false, private val focus: SoundFocus = AudioFocus(context),
) : SoundOutput {
    override var report: (ULong, SoundReport) -> Unit = { _, _ -> }
    override var settle: (() -> Unit) -> Unit = {}
    override var happened: (PlayerEvent) -> Unit = {}
    override var isWanted = false
        set(value) {
            field = value
            listen()
        }

    private var loaded: LoadedSound? = null
    private var prepared: PreparedFile? = null
    private val maker = SpeechMaker()
    /** The number of the last `Activate`, until the focus is let go. */
    private var activation: ULong? = null
    /** The system has given the focus, and not taken it. */
    private var hasFocus = false
        set(value) {
            field = value
            loaded?.maySound = maySound
        }
    /** The last `Activate` is answered, and no output was lost since. */
    private var isActivated = false
        set(value) {
            field = value
            loaded?.maySound = maySound
        }
    /** Else nothing sounds: the core can still say that something plays before it hears what happened. */
    private val maySound get() = hasFocus && isActivated
    /** The system stopped a sound that was wanted, and that has not ended. */
    private var isInterrupted = false
    /** An output was lost, and the core has not heard of it yet: until then an `Activate` is of an older answer. */
    private var isOutputLost = false
    /** How often something happened to the focus or the output. */
    private var happenings = 0

    init { focus.happened = ::focusHappened }

    private fun focusHappened(event: PlayerEvent) {
        // The core says so too, but only once it has heard of it.
        when (event) {
            PlayerEvent.OutputLost -> {
                isOutputLost = true
                // Now only the user goes on.
                isInterrupted = false
                loaded?.plays = false
                isActivated = false
            }
            PlayerEvent.InterruptionBegan -> {
                isInterrupted = isInterrupted || isWanted
                loaded?.plays = false
                hasFocus = false
            }
            is PlayerEvent.InterruptionEnded -> hasFocus = event.resumes
            else -> {}
        }
        happened(event)
        listen()
        happenings += 1
        val last = happenings
        settle { if (happenings == last) coreHasHeard(event) }
    }

    /** It has also said whether the sound goes on. */
    private fun coreHasHeard(event: PlayerEvent) {
        isOutputLost = false
        if (event !is PlayerEvent.InterruptionEnded) return
        isInterrupted = false
        listen()
        letGoIfUnwanted()
    }

    /** Headphones that are pulled out while a call interrupts it must not leave the speaker to go on. */
    private fun listen() { focus.hearsOutput = isInterrupted || isWanted }

    /** The core keeps the focus in a pause, but not one that came back when nobody wants it, or that of what is finished. */
    private fun letGoIfUnwanted() {
        if (!hasFocus || loaded?.isWanted == true) return
        letGo()
    }

    private fun letGo() {
        hasFocus = false
        focus.abandon()
    }

    private fun activate(number: ULong) {
        activation = number
        var isAnswered = false
        focus.request { isThere ->
            isAnswered = true
            // Only the last one counts.
            if (activation == number) {
                isActivated = isThere && !isOutputLost
                // The system can have given it back after a call, and still not let the app use it.
                if (isThere) hasFocus = true else letGo()
            }
            report(number, if (isThere) SoundReport.Activated else SoundReport.ActivationFailed)
        }
        // It may be refused, whatever was there before.
        if (!isAnswered) isActivated = false
    }

    override fun carryOut(command: PlayerCommand, core: KoroPlayerInterface) {
        val number = command.number
        when (val action = command.action) {
            is PlayerAction.Load -> {
                loaded?.end()
                val ready = prepared?.takeIf { it.number == action.prepared }
                if (ready != null) prepared = null
                val player = ready?.take() ?: playerOf(action.file)
                if (action.start > 0) player.seekTo(milliseconds(action.start))
                loaded = LoadedSound(number, player, action.rate, action.plays, maySound, null, this, ::soundIsOver)
            }
            is PlayerAction.Speak -> {
                loaded?.end()
                val speech = SpeechSource { from, count -> core.take(number, from, count) }
                val player = newPlayer(EarlySound(context)).apply { setMediaSource(speech) }
                loaded = LoadedSound(number, player, action.rate, action.plays, maySound, speech, this, ::soundIsOver)
            }
            PlayerAction.Make -> maker.make(core, number) { report(number, it) }
            PlayerAction.Start -> loaded?.plays = true
            PlayerAction.Stop -> {
                loaded?.plays = false
                focus.stopWaiting()
            }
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
            PlayerAction.Activate -> activate(number)
            PlayerAction.Deactivate -> {
                activation = null
                letGo()
            }
        }
    }

    /** A sound ended or failed. What comes next may be loaded in the answer to that. */
    private fun soundIsOver() = settle(::letGoIfUnwanted)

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
    maySound: Boolean,
    private val speech: SpeechSource?,
    private val output: SoundOutput,
    private val told: () -> Unit,
) : Player.Listener {
    var plays = plays
        set(value) {
            field = value
            if (isOver) return
            letPlay()
            tell()
        }
    /** Else the sound waits. */
    var maySound = maySound
        set(value) {
            if (field == value) return
            field = value
            if (isOver) return
            letPlay()
            tell()
        }
    private val sounds get() = plays && maySound
    /** It plays, or would if it could. */
    val isWanted get() = plays && !hasEnded && !isOver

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
        player.playWhenReady = sounds
        began = null
        if (speech == null) return
        // A pause drops the group of sentences that is not whole, and it is made again. So the player must not keep some of it.
        // Stopped it knows its place, and also looks for sound no more.
        if (sounds) player.prepare() else player.stop()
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
        told()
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
        if (state == Player.STATE_ENDED && sounds && !hasEnded) {
            hasEnded = true
            report(number, SoundReport.Ended)
            told()
        }
        val canRunDry = speech != null && isLoaded && state == Player.STATE_BUFFERING
        if (sounds && (state == Player.STATE_READY || canRunDry)) clock.postDelayed(ticker, 50)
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
            output.settle { if (sounds && !isOver) player.prepare() }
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
