package koro

import android.os.SystemClock
import kotlin.math.abs
import uniffi.koro.Folder
import uniffi.koro.PlayerShown
import uniffi.koro.PlayerState

/** What the system shows of the player: on the lock screen, among the notifications and on headphones. */
interface NowPlayingSurface {
    /** `jumps`: the time is another one than the system has counted to by itself. */
    fun show(content: NowPlaying.Content, seconds: Double?, jumps: Boolean)
    fun withdraw()
}

/** Decides what of the player reaches the system, and when: only what changed, and the time only when it strays from what the
 * system counts by itself. */
class NowPlaying(private val clock: () -> Long = SystemClock::elapsedRealtime) {
    enum class Progress { PLAYING, PREPARING, PAUSED }

    data class Content(
        val entry: String,
        val title: String,
        val folder: String,
        val duration: Double?,
        val cover: String?,
        val progress: Progress,
        val rate: Double,
        // What can be done now.
        val canSeek: Boolean,
        val canSkip: Boolean,
        val canGoNext: Boolean,
        val canGoPrevious: Boolean,
    )

    /** None in most tests. */
    var surface: NowPlayingSurface? = null
    private var shown: PlayerShown? = null
    private var content: Content? = null
    /** What the system was told last, and when. Speech has no time. */
    private var time: Pair<Double, Long>? = null

    fun show(shown: PlayerShown, folder: Folder?) {
        val entry = shown.entry
        if (!shown.isOffered || entry == null) {
            if (this.shown == null) return
            this.shown = null
            content = null
            time = null
            surface?.withdraw()
            return
        }
        this.shown = shown
        tell(shown, entry, folder, shown.seconds.takeIf { shown.canSeek })
    }

    /** Its folder can have another name or cover. */
    fun foldersChanged(find: (String?) -> Folder?) {
        val shown = shown ?: return
        tell(shown, shown.entry ?: return, find(shown.folder), counted())
    }

    private fun tell(shown: PlayerShown, entry: String, folder: Folder?, seconds: Double?) {
        val held = HeldEntry(shown)
        val reason = if (held.preparesSpeech) "Preparing speech…" else held.notice?.text
        val new = Content(
            entry, shown.title, listOfNotNull(reason, folder?.name ?: "Koro").joinToString(" · "),
            shown.duration.takeIf { shown.canSeek }, folder?.cover,
            when (shown.state) {
                PlayerState.Playing -> Progress.PLAYING
                PlayerState.Preparing -> Progress.PREPARING
                else -> Progress.PAUSED
            },
            shown.rate, shown.canSeek, shown.canSkip, shown.canGoNext, shown.canGoPrevious,
        )
        val counted = counted()
        val strays = if (seconds == null || counted == null) (seconds == null) != (counted == null) else abs(counted - seconds) > 0.5
        if (new == content && !strays) return
        val jumps = strays && content?.entry == entry
        content = new
        time = seconds?.let { it to clock() }
        surface?.show(new, seconds, jumps)
    }

    /** Where the system is by now. */
    private fun counted(): Double? {
        val (seconds, since) = time ?: return null
        val content = content?.takeIf { it.progress == Progress.PLAYING } ?: return seconds
        return seconds + (clock() - since) / 1000.0 * content.rate
    }
}
