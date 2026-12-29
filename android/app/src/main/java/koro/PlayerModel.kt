package koro

import android.annotation.SuppressLint
import android.content.Context
import android.os.PowerManager
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.core.content.edit
import kotlin.math.abs
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import uniffi.koro.ButtonSource
import uniffi.koro.KoroPlayerInterface
import uniffi.koro.PlayerAnswer
import uniffi.koro.PlayerButton
import uniffi.koro.PlayerEvent
import uniffi.koro.PlayerFailure
import uniffi.koro.PlayerQuestion
import uniffi.koro.PlayerShown
import uniffi.koro.PlayerState
import uniffi.koro.ReaderEvent
import uniffi.koro.ReaderMove
import uniffi.koro.ShownReader
import uniffi.koro.Speech
import uniffi.koro.SpokenWord
import uniffi.koro.WaitingFor

/** What the user has set for the player on this phone. */
interface PlayerSettings {
    var rate: Double?
    var showsRemainingTime: Boolean
    /** The voice of the app; none until the user chose one. */
    var voice: Speech?
}

class StoredSettings(context: Context) : PlayerSettings {
    private val stored = context.getSharedPreferences("player", Context.MODE_PRIVATE)
    override var rate: Double?
        get() = stored.getFloat("rate", 0f).takeIf { it > 0 }?.let { "$it".toDouble() }
        set(value) = stored.edit { putFloat("rate", value?.toFloat() ?: 0f) }
    override var showsRemainingTime: Boolean
        get() = stored.getBoolean("showsRemainingTime", false)
        set(value) = stored.edit { putBoolean("showsRemainingTime", value) }
    override var voice: Speech?
        get() = stored.getString("voice", null)?.let { Speech(it, stored.getString("voiceSpeed", null)?.toDoubleOrNull() ?: 1.0) }
        set(value) = stored.edit {
            putString("voice", value?.voice)
            putString("voiceSpeed", value?.speed?.toString())
        }
}

/** Keeps the processor from sleeping. */
interface Awake {
    fun hold()
    fun letGo()
}

class WakeLock(context: Context) : Awake {
    private val lock = context.getSystemService(PowerManager::class.java)
        .newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "Koro:playback").apply { setReferenceCounted(false) }
    // It is let go when nothing plays any more, however long that takes: a book can be of twenty hours.
    @SuppressLint("WakelockTimeout")
    override fun hold() { if (!lock.isHeld) lock.acquire() }
    override fun letGo() { if (lock.isHeld) lock.release() }
}

/** It sounds, or is about to. What waits is not: a file or a voice may never come. */
val PlayerShown.isActive get() = state == PlayerState.Playing || state == PlayerState.Preparing

/** The one the core begins with. */
private val firstVoice = Speech("phonon:Teddy", 1.0)

/** What the player holds, without the time. */
data class HeldEntry(
    val state: PlayerState = PlayerState.Idle,
    val entry: String? = null,
    val title: String = "",
    val folder: String? = null,
    /** The button is Pause, also while it loads. */
    val isWanted: Boolean = false,
    /** It was only opened: no mini player. */
    val isPreview: Boolean = false,
    val question: PlayerQuestion? = null,
    val skipped: String? = null,
    val rate: Double = 1.0,
    /** Speech that is to be heard is still made. */
    val preparesSpeech: Boolean = false,
) {
    constructor(shown: PlayerShown) : this(
        shown.state, shown.entry, shown.title, shown.folder, shown.isWanted, shown.isPreview, shown.question, shown.skipped,
        shown.rate, shown.state == PlayerState.Preparing && !shown.canSeek,
    )

    val waitsForModel get() = state == PlayerState.Waiting(WaitingFor.MODEL)

    /** The entry, when the user wants to hear it and its chosen file is not aligned yet. */
    val awaitedFile get() = entry.takeIf { isWanted && state == PlayerState.Waiting(WaitingFor.FILE) }

    class Message(val text: String, val isFailure: Boolean)

    /** Why it does not play, and what was passed over since it could not be played. */
    val messages: List<Message>
        // `WaitingRecording` says more of a file.
        get() = listOfNotNull(notice.takeIf { state != PlayerState.Waiting(WaitingFor.FILE) }, skipped?.let { Message("Skipped “$it”: the audio can't be played", false) })

    val notice: Message?
        get() = when (state) {
            is PlayerState.Waiting -> Message(
                when (state.v1) {
                    WaitingFor.MODEL -> "The voice is not on this device yet"
                    WaitingFor.NO_TEXT -> "There is no text to speak here"
                    WaitingFor.FILE -> "Its recording is not aligned yet"
                    WaitingFor.MISSING -> "Its audio is not on this device"
                    WaitingFor.FREED -> "Its audio was removed from this device"
                },
                false,
            )
            is PlayerState.Failed -> Message(
                when (val reason = state.v1) {
                    PlayerFailure.NoAudio -> "The audio file is missing"
                    PlayerFailure.Unplayable -> "The audio can't be played"
                    is PlayerFailure.Library -> "The library cannot be read: ${reason.v1}"
                },
                true,
            )
            PlayerState.Idle, PlayerState.Preparing, PlayerState.Playing, PlayerState.Paused, PlayerState.Finished -> null
        }
}

/**
 * What plays, for the screens. The core decides: this takes events to it one after the other, and its commands to the sound.
 * There is one in the process, as there is one library; events wait until that is open. All of it is on the main thread but
 * the calls of the core, which are made on `io`.
 *
 * What it shows comes 20 times a second. It is kept in parts, so that a screen hears only of what it shows.
 */
class PlayerModel(
    private val sound: SoundOutput,
    val settings: PlayerSettings,
    private val scope: CoroutineScope,
    private val io: CoroutineDispatcher,
    private val store: () -> Unit,
    private val awake: Awake?,
    private val core: suspend () -> KoroPlayerInterface,
) {
    var held by mutableStateOf(HeldEntry())
        private set
    /** The one that is spoken, or where the sound rests. */
    var word by mutableStateOf<SpokenWord?>(null)
        private set
    /** The voice of the app, for what has none of its own. */
    var voice by mutableStateOf(settings.voice ?: firstVoice)
        private set
    /** Speech is made for nobody any more, and other work can have the engine. */
    var speechEnded: () -> Unit = {}
    /** Told the entry that begins to wait for its chosen file, which the user wants to hear. */
    var wantsFile: (String) -> Unit = {}
    private var wantsSpeech = false
    /** Told everything that is shown. */
    var told: (PlayerShown) -> Unit = {}
    private val readers = mutableListOf<ReaderPlayback>()
    private var lastReader = 0uL
    /** What is done one after the other. An event is done once its answer is taken, so the answers keep their order too. */
    private val steps = Channel<suspend (KoroPlayerInterface) -> Unit>(Channel.UNLIMITED)

    init {
        sound.report = { number, report -> send(PlayerEvent.Sound(number, report)) }
        sound.settle = ::settle
        sound.happened = ::send
        settings.rate?.let { send(PlayerEvent.Button(ButtonSource.System, PlayerButton.SetRate(it))) }
        if (voice != firstVoice) send(PlayerEvent.VoiceChosen(voice))
        send(PlayerEvent.Launched)
        scope.launch {
            val core = core()
            for (step in steps) step(core)
        }
    }

    // Events.

    fun send(event: PlayerEvent) {
        steps.trySend { core -> take(withContext(io) { core.handle(event) }, core) }
    }

    /** A button. What the user has just read comes first, since Play starts there. */
    fun press(button: PlayerButton, from: ButtonSource) {
        if (button is PlayerButton.SetRate) settings.rate = button.v1
        tellPlaces()
        send(PlayerEvent.Button(from, button))
    }

    /** Chooses the voice of the app. */
    fun choose(voice: Speech) {
        if (voice == this.voice) return
        this.voice = voice
        settings.voice = voice
        send(PlayerEvent.VoiceChosen(voice))
    }

    /** Every reader tells a place it still waits with, for the text to be still. */
    fun tellPlaces() { for (reader in readers.toList()) reader.tellPlace() }

    /** Waits until the core has all events so far, and their answers are taken. */
    suspend fun settle() {
        val done = CompletableDeferred<Unit>()
        settle { done.complete(Unit) }
        done.await()
    }

    /** As `settle`, and calls back. */
    fun settle(done: () -> Unit) { steps.trySend { done() } }

    private fun take(answer: PlayerAnswer, core: KoroPlayerInterface) {
        for (command in answer.commands) sound.carryOut(command, core)
        answer.shown?.let(::show)
        if (answer.stores) store()
        if (wantsSpeech && !answer.wantsSpeech) speechEnded()
        wantsSpeech = answer.wantsSpeech
    }

    private fun show(shown: PlayerShown) {
        // The system does not let the phone sleep while it sounds, but it does while speech is made and nothing sounds yet.
        if (shown.isActive) awake?.hold() else awake?.letGo()
        sound.isWanted = shown.isWanted
        val awaited = held.awaitedFile
        held = HeldEntry(shown)
        held.awaitedFile?.let { if (it != awaited) wantsFile(it) }
        word = shown.word
        for (one in shown.readers) readers.find { it.id == one.reader }?.show(one)
        told(shown)
    }

    // Readers.

    /** Registers a reader. Who asked for it closes it. */
    fun reader(): ReaderPlayback {
        lastReader += 1u
        return ReaderPlayback(this, lastReader).also { readers += it }
    }

    fun close(reader: ReaderPlayback) {
        if (reader !in readers) return
        // What was read last is told before that.
        reader.tellPlace()
        readers -= reader
        send(PlayerEvent.Reader(reader.id, ReaderEvent.Closed))
    }
}

/** What the player says to one open reader. It is there as long as the user can come back to the text, also under another
 * screen, where the text itself is not kept. */
class ReaderPlayback(private val player: PlayerModel, val id: ULong) {
    /** Without the time. */
    data class Status(
        val follows: Boolean,
        val isAway: Boolean,
        /** What the bar controls. */
        val entry: String,
        val controlsSound: Boolean,
        /** The button is Pause. */
        val isWanted: Boolean,
        /** Else the bar moves in the text. */
        val hasAudio: Boolean,
        val canSkip: Boolean,
        val canGoNext: Boolean,
        val canGoPrevious: Boolean,
    )

    data class Progress(val seconds: Double = 0.0, val duration: Double? = null, val share: Double = 0.0)

    /** None until the core knows the reader. */
    var status by mutableStateOf<Status?>(null)
        private set
    var progress by mutableStateOf(Progress())
        private set
    /** Where the text goes with the sound; none when it stays. */
    var along: SpokenWord? = null
        private set
    /** Where the text has to go. Another number than `moved` goes there. */
    var go: ReaderMove? = null
        private set
    /** The last place the player sent the text to. */
    var moved = 0uL
    /** The core was told of the reader. It needs a place for that, and a chapter that cannot be read has none. */
    var isRegistered = false
    /** Told after each answer that shows this reader. */
    var changed: () -> Unit = {}
    /** Tells the place that was read, if that is still to come. */
    var tellPlace: () -> Unit = {}

    fun send(event: ReaderEvent) = player.send(PlayerEvent.Reader(id, event))

    fun press(button: PlayerButton) = player.press(button, ButtonSource.Reader(id))

    fun show(shown: ShownReader) {
        val now = Status(
            shown.follows, shown.isAway, shown.entry, shown.controlsSound, shown.isWanted, shown.hasAudio, shown.canSkip,
            shown.canGoNext, shown.canGoPrevious,
        )
        val isOther = now != status
        status = now
        val new = Progress(shown.seconds, shown.duration, shown.share)
        // While the sound goes on the bar would move by less than anybody sees.
        val isSmall = abs(new.seconds - progress.seconds) < 0.25 && new.duration == progress.duration && !isOther
        if (!(isSmall && now.isWanted && now.hasAudio)) progress = new
        along = shown.along
        go = shown.go
        changed()
    }
}
