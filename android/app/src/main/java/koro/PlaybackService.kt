package koro

import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.graphics.Bitmap
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.LinearGradient
import android.graphics.Paint
import android.graphics.Shader
import android.graphics.Typeface
import android.os.Looper
import androidx.annotation.OptIn
import androidx.core.net.toUri
import androidx.media3.common.C
import androidx.media3.common.MediaItem
import androidx.media3.common.MediaMetadata
import androidx.media3.common.PlaybackParameters
import androidx.media3.common.Player
import androidx.media3.common.SimpleBasePlayer
import androidx.media3.common.util.UnstableApi
import androidx.media3.session.CommandButton
import androidx.media3.session.MediaSession
import androidx.media3.session.MediaSessionService
import com.google.common.util.concurrent.ListenableFuture
import com.google.common.util.concurrent.SettableFuture
import java.io.ByteArrayOutputStream
import java.io.File
import uniffi.koro.ButtonSource
import uniffi.koro.PlayerButton
import uniffi.koro.SeekTarget

/**
 * Keeps the app alive while it plays, with one media session for files, speech and the way between them. Media3 brings it to the
 * foreground when the player of the session plays, and lets it go ten minutes after. It opens no library.
 */
@OptIn(UnstableApi::class)
class PlaybackService : MediaSessionService() {
    private lateinit var player: SessionPlayer
    private lateinit var session: MediaSession

    override fun onCreate() {
        super.onCreate()
        player = (application as KoroApp).sessionPlayer
        session = sessionOf(this, player)
        if (player.isShown) addSession(session)
    }

    /** None in a new process, where nothing plays: then Media3 ends the service. */
    override fun onGetSession(controllerInfo: MediaSession.ControllerInfo) = session.takeIf { player.isShown }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        super.onStartCommand(intent, flags, startId)
        // A new process would have nothing to go on with.
        return START_NOT_STICKY
    }

    /** The app was swiped away. Media3 would also end speech that is still prepared. */
    override fun onTaskRemoved(rootIntent: Intent?) { if (!player.playWhenReady) pauseAllPlayersAndStopSelf() }

    override fun onDestroy() {
        // The notification goes with it.
        session.release()
        super.onDestroy()
    }
}

/** The skips are beside Play, and what leads to another chapter outside them: a wrong touch there loses the place. */
@OptIn(UnstableApi::class)
fun sessionOf(context: Context, player: Player, id: String = ""): MediaSession {
    fun button(icon: Int, name: String, command: Int, vararg slots: Int) =
        CommandButton.Builder(icon).setDisplayName(name).setPlayerCommand(command).setSlots(*slots).build()
    // Without the overflow the lock screen would not have the last two.
    val buttons = listOf(
        button(CommandButton.ICON_SKIP_BACK_10, "Skip back 10 seconds", Player.COMMAND_SEEK_BACK, CommandButton.SLOT_BACK),
        button(CommandButton.ICON_SKIP_FORWARD_10, "Skip forward 10 seconds", Player.COMMAND_SEEK_FORWARD, CommandButton.SLOT_FORWARD),
        button(
            CommandButton.ICON_PREVIOUS, "Previous", Player.COMMAND_SEEK_TO_PREVIOUS,
            CommandButton.SLOT_BACK_SECONDARY, CommandButton.SLOT_OVERFLOW),
        button(
            CommandButton.ICON_NEXT, "Next", Player.COMMAND_SEEK_TO_NEXT,
            CommandButton.SLOT_FORWARD_SECONDARY, CommandButton.SLOT_OVERFLOW),
    )
    val open = PendingIntent.getActivity(context, 0, Intent(context, MainActivity::class.java), PendingIntent.FLAG_IMMUTABLE)
    // The system counts the time on by itself, and it is told when that strays.
    return MediaSession.Builder(context, player).setId(id).setSessionActivity(open).setMediaButtonPreferences(buttons)
        .setPeriodicPositionUpdateEnabled(false).build()
}

/** The player of the media session. It plays nothing: it shows what `PlayerModel` shows, and its buttons are events for that. */
@OptIn(UnstableApi::class)
class SessionPlayer(
    private val context: Context, private val press: (PlayerButton) -> Unit, private val settle: (() -> Unit) -> Unit,
) : SimpleBasePlayer(Looper.getMainLooper()), NowPlayingSurface {
    constructor(context: Context, player: PlayerModel) : this(context, { player.press(it, ButtonSource.System) }, player::settle)

    private var content: NowPlaying.Content? = null
    private var position = PositionSupplier.ZERO
    /** The time is told anew, in milliseconds. Only for the next state. */
    private var jump: Long? = null
    private var metadata = MediaMetadata.EMPTY
    val isShown get() = content != null

    override fun show(content: NowPlaying.Content, seconds: Double?, jumps: Boolean) {
        val old = this.content
        this.content = content
        val now = Math.round((seconds ?: 0.0) * 1000)
        position = if (seconds != null && content.progress == NowPlaying.Progress.PLAYING) {
            PositionSupplier.getExtrapolating(now, content.rate.toFloat())
        } else {
            PositionSupplier.getConstant(now)
        }
        if (old == null || old.title != content.title || old.folder != content.folder || old.cover != content.cover) {
            metadata = metadataOf(content)
        }
        jump = now.takeIf { jumps }
        invalidateState()
        jump = null
        // It is there from the first Play on, also if that has to wait. The system may have ended it since, in a long pause.
        if (old == null || content.progress != NowPlaying.Progress.PAUSED) try {
            context.startService(Intent(context, PlaybackService::class.java))
        } catch (error: IllegalStateException) {
            // Not from the background. Then there is no focus either, and the core pauses.
            android.util.Log.w("Koro", "The service cannot start", error)
        }
    }

    override fun withdraw() {
        content = null
        position = PositionSupplier.ZERO
        invalidateState()
        context.stopService(Intent(context, PlaybackService::class.java))
    }

    private fun metadataOf(content: NowPlaying.Content): MediaMetadata {
        val builder = MediaMetadata.Builder().setTitle(content.title).setArtist(content.folder)
        val cover = content.cover?.let(::File)?.takeIf { it.exists() }
        if (cover != null) builder.setArtworkUri(cover.toUri())
        else builder.setArtworkData(drawCover(content.title), MediaMetadata.PICTURE_TYPE_FRONT_COVER)
        return builder.build()
    }

    override fun getState(): State {
        val state = State.Builder().setSeekBackIncrementMs(10_000).setSeekForwardIncrementMs(10_000)
        val content = content ?: return state.build()
        val commands = Player.Commands.Builder()
            .addAll(
                Player.COMMAND_PLAY_PAUSE, Player.COMMAND_GET_CURRENT_MEDIA_ITEM, Player.COMMAND_GET_TIMELINE, Player.COMMAND_GET_METADATA)
            .addIf(Player.COMMAND_SEEK_IN_CURRENT_MEDIA_ITEM, content.canSeek)
            .addIf(Player.COMMAND_SEEK_BACK, content.canSkip).addIf(Player.COMMAND_SEEK_FORWARD, content.canSkip)
            .addIf(Player.COMMAND_SEEK_TO_NEXT, content.canGoNext).addIf(Player.COMMAND_SEEK_TO_PREVIOUS, content.canGoPrevious)
            .build()
        val item = MediaItemData.Builder(content.entry)
            .setMediaItem(MediaItem.Builder().setMediaId(content.entry).build()).setMediaMetadata(metadata)
            .setDurationUs(content.duration?.let { Math.round(it * C.MICROS_PER_SECOND) } ?: C.TIME_UNSET)
            .setIsSeekable(content.canSeek).build()
        state.setAvailableCommands(commands).setPlaylist(listOf(item)).setCurrentMediaItemIndex(0)
            // The time of a file stands while it is prepared. Speech has none, and for buffering the system shows a wheel in place of
            // Pause, for as long as it is made.
            .setPlaybackState(if (content.progress == NowPlaying.Progress.PREPARING && content.canSeek) STATE_BUFFERING else STATE_READY)
            .setPlayWhenReady(content.progress != NowPlaying.Progress.PAUSED, PLAY_WHEN_READY_CHANGE_REASON_USER_REQUEST)
            .setPlaybackParameters(PlaybackParameters(content.rate.toFloat())).setContentPositionMs(position)
        jump?.let { state.setPositionDiscontinuity(DISCONTINUITY_REASON_INTERNAL, it) }
        return state.build()
    }

    /** Until the core has answered, the system shows what the button leads to. */
    private fun done(button: PlayerButton?): ListenableFuture<*> {
        val done = SettableFuture.create<Unit>()
        button?.let(press)
        settle { done.set(Unit) }
        return done
    }

    override fun handleSetPlayWhenReady(playWhenReady: Boolean) = done(if (playWhenReady) PlayerButton.Play else PlayerButton.Pause)

    override fun handleSeek(mediaItemIndex: Int, positionMs: Long, seekCommand: Int): ListenableFuture<*> {
        val entry = content?.entry
        return done(when (seekCommand) {
            COMMAND_SEEK_BACK -> PlayerButton.Skip(-10.0)
            COMMAND_SEEK_FORWARD -> PlayerButton.Skip(10.0)
            COMMAND_SEEK_TO_NEXT -> PlayerButton.Next
            COMMAND_SEEK_TO_PREVIOUS -> PlayerButton.Previous
            COMMAND_SEEK_IN_CURRENT_MEDIA_ITEM ->
                entry?.takeIf { positionMs != C.TIME_UNSET }?.let { PlayerButton.Seek(it, SeekTarget.Seconds(positionMs / 1000.0)) }
            else -> null
        })
    }
}

/** The art of what has no cover, always the same for a title. The system makes the corners round. */
fun drawCover(title: String, side: Int = 320): ByteArray {
    val hash = title.toByteArray().fold(0u) { hash, byte -> (hash + byte.toUByte()) * 31u }
    val hue = (hash % 360u).toFloat()
    val image = Bitmap.createBitmap(side, side, Bitmap.Config.ARGB_8888)
    val canvas = Canvas(image)
    val size = side.toFloat()
    val paint = Paint(Paint.ANTI_ALIAS_FLAG)
    val colors = listOf(0.8f, 0.55f).map { Color.HSVToColor(floatArrayOf(hue, 0.4f, it)) }
    paint.shader = LinearGradient(0f, 0f, size, size, colors[0], colors[1], Shader.TileMode.CLAMP)
    canvas.drawRect(0f, 0f, size, size, paint)
    paint.apply {
        shader = null
        color = Color.argb(204, 255, 255, 255)
        textAlign = Paint.Align.CENTER
        textSize = size * 0.4f
        typeface = Typeface.create(Typeface.SERIF, Typeface.BOLD)
    }
    canvas.drawText(initial(title), size / 2, (size - paint.ascent() - paint.descent()) / 2, paint)
    return ByteArrayOutputStream().also { image.compress(Bitmap.CompressFormat.PNG, 100, it) }.toByteArray()
}

/** Without the number a title can begin with, such as "05 - ". */
internal fun initial(title: String): String {
    val start = title.indexOfFirst(Char::isLetter).coerceAtLeast(0)
    if (title.isEmpty()) return ""
    return String(Character.toChars(title.codePointAt(start))).uppercase()
}
