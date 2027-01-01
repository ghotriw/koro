package koro

import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Slider
import androidx.compose.material3.SliderState
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.semantics.stateDescription
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import java.util.Locale
import kotlin.math.ceil
import kotlin.math.roundToInt
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import uniffi.koro.ButtonSource
import uniffi.koro.PlayDirection
import uniffi.koro.PlayerButton
import uniffi.koro.PlayerState
import uniffi.koro.ReadingChapter
import uniffi.koro.SeekTarget

private const val SKIP = 10.0
private val rates = listOf(0.7, 0.8, 0.9, 1.0, 1.25, 1.5, 1.75)

/** The player of a reader: the time, a slider and the buttons, for the chapter that the core says. `chapter` is that
 * one as it is shown, to move in one without audio. */
@Composable
fun PlayerBar(playback: ReaderPlayback, chapter: ReadingChapter?, press: (PlayerButton) -> Unit) {
    val held = LocalLibrary.current.player.held
    val status = playback.status ?: return
    val hasAudio = status.hasAudio
    Surface(tonalElevation = 3.dp) {
        Column(Modifier.fillMaxWidth().navigationBarsPadding().padding(horizontal = 16.dp, vertical = 4.dp), Arrangement.Top, Alignment.CenterHorizontally) {
            Row(Modifier.widthIn(max = 480.dp), Arrangement.spacedBy(8.dp), Alignment.CenterVertically) {
                // Another chapter must not get what the user drags in this one.
                val (entry, progress) = status.entry to playback.progress
                key(entry) {
                    PlayerProgress(progress, hasAudio, Modifier.weight(1f)) { share ->
                        val duration = progress.duration
                        val text = chapter?.text
                        val target = when {
                            duration != null -> SeekTarget.Seconds(share * duration)
                            text != null -> SeekTarget.Offset((share * (chapter.end - chapter.start).toInt()).toUInt(), text)
                            else -> return@PlayerProgress
                        }
                        press(PlayerButton.Seek(entry, target))
                    }
                }
                Rate(held.rate) { press(PlayerButton.SetRate(it)) }
            }
            Row(verticalAlignment = Alignment.CenterVertically) {
                Button("Previous", R.drawable.previous, 24.dp, status.canGoPrevious) { press(PlayerButton.Previous) }
                Button("Skip back 10 seconds", R.drawable.back_ten, 32.dp, status.canSkip, "10") { press(PlayerButton.Skip(-SKIP)) }
                Button(if (status.isWanted) "Pause" else "Play", if (status.isWanted) R.drawable.pause else R.drawable.play, 40.dp) {
                    press(if (status.isWanted) PlayerButton.Pause else PlayerButton.Play)
                }
                Button("Skip forward 10 seconds", R.drawable.forward_ten, 32.dp, status.canSkip, "10") { press(PlayerButton.Skip(SKIP)) }
                Button("Next", R.drawable.next, 24.dp, status.canGoNext) { press(PlayerButton.Next) }
            }
        }
    }
}

@Composable
private fun Button(name: String, icon: Int, size: Dp, isEnabled: Boolean = true, inside: String? = null, act: () -> Unit) {
    IconButton(act, Modifier.size(56.dp), isEnabled) {
        Box(contentAlignment = Alignment.Center) {
            Icon(painterResource(icon), name, Modifier.size(size))
            if (inside != null) Text(inside, Modifier.padding(top = 3.dp), fontSize = 8.sp, fontWeight = FontWeight.Bold)
        }
    }
}

@Composable
private fun Rate(rate: Double, choose: (Double) -> Unit) {
    var isOpen by remember { mutableStateOf(false) }
    Box {
        val spoken = Modifier.semantics {
            contentDescription = "Playback speed"
            stateDescription = named(rate)
        }
        TextButton({ isOpen = true }, spoken) { Text(named(rate), style = MaterialTheme.typography.labelMedium, color = MaterialTheme.colorScheme.onSurfaceVariant) }
        DropdownMenu(isOpen, { isOpen = false }) {
            for (one in rates) DropdownMenuItem(
                text = { Text(named(one)) },
                trailingIcon = if (one == rate) ({ Icon(painterResource(R.drawable.check), "Current") }) else null,
                onClick = {
                    isOpen = false
                    choose(one)
                },
            )
        }
    }
}

fun named(rate: Double) = "${"$rate".removeSuffix(".0")}×"

@OptIn(ExperimentalMaterial3Api::class)
@Composable
private fun PlayerProgress(progress: ReaderPlayback.Progress, hasAudio: Boolean, modifier: Modifier, seek: (Double) -> Unit) {
    val settings = LocalLibrary.current.player.settings
    var showsRemaining by remember { mutableStateOf(settings.showsRemainingTime) }
    /** Where the user holds the slider. */
    var dragged by remember { mutableStateOf<Float?>(null) }
    val share = dragged ?: progress.share.toFloat()
    val seconds = progress.duration?.let { duration -> dragged?.let { it * duration } } ?: progress.seconds
    val style = MaterialTheme.typography.labelMedium.copy(color = MaterialTheme.colorScheme.onSurfaceVariant, fontFeatureSettings = "tnum")
    Row(modifier, Arrangement.spacedBy(8.dp), Alignment.CenterVertically) {
        if (hasAudio) Text(time(seconds), style = style)
        Slider(
            remember { SliderState() }.apply { value = share.coerceIn(0f, 1f) },
            { dragged = it },
            Modifier.weight(1f).semantics { contentDescription = "Chapter progress" },
            thumb = {
                Box(Modifier.size(24.dp), Alignment.Center) {
                    Box(Modifier.size(6.dp).background(koroAccent, CircleShape))
                }
            },
            track = { state ->
                val inactive = MaterialTheme.colorScheme.onSurface.copy(alpha = 0.18f)
                Box(Modifier.fillMaxWidth().height(4.dp).background(inactive, CircleShape)) {
                    Box(Modifier.fillMaxWidth(state.value).height(4.dp).background(koroAccent, CircleShape))
                }
            },
            onValueChangeFinished = {
                dragged?.let { seek(it.toDouble()) }
                dragged = null
            },
        )
        val duration = progress.duration
        if (duration != null) {
            val name = if (showsRemaining) "Remaining time" else "Total time"
            Text(
                if (showsRemaining) "−" + time(ceil(duration - seconds)) else time(duration),
                Modifier.clickable {
                    showsRemaining = !showsRemaining
                    settings.showsRemainingTime = showsRemaining
                }.semantics { stateDescription = name },
                style = style,
            )
        } else {
            Box(contentAlignment = Alignment.CenterEnd) {
                if (!hasAudio) Text("100%", style = style, color = androidx.compose.ui.graphics.Color.Transparent,
                    modifier = Modifier.clearAndSetSemantics {})
                Text(if (hasAudio) "––:––" else "${(share * 100).roundToInt()}%", style = style)
            }
        }
    }
}

fun time(seconds: Double): String {
    if (!seconds.isFinite() || seconds <= 0) return "0:00"
    val all = seconds.toInt()
    val (hours, minutes, rest) = Triple(all / 3600, all % 3600 / 60, all % 60)
    return if (hours > 0) String.format(Locale.ROOT, "%d:%02d:%02d", hours, minutes, rest) else String.format(Locale.ROOT, "%d:%02d", minutes, rest)
}

/** Only when it takes long enough to be asked about. A touch goes through it to the text. */
@Composable
fun PreparingSpeech(isShown: Boolean) {
    var isLate by remember { mutableStateOf(false) }
    LaunchedEffect(isShown) {
        isLate = false
        if (isShown) {
            delay(400)
            isLate = true
        }
    }
    if (!isShown || !isLate) return
    Row(
        Modifier.background(MaterialTheme.colorScheme.surfaceContainerHigh, CircleShape).padding(horizontal = 16.dp, vertical = 10.dp),
        Arrangement.spacedBy(8.dp),
        Alignment.CenterVertically,
    ) {
        CircularProgressIndicator(Modifier.size(16.dp), color = koroAccent, strokeWidth = 2.dp)
        Text("Preparing speech…", color = MaterialTheme.colorScheme.onSurface, style = MaterialTheme.typography.labelLarge)
    }
}

/** The same notice above the reader controls and the mini player. */
@Composable
fun PlayerBanner(held: HeldEntry) {
    if (held.notice == null && held.skipped == null) return
    val voices = LocalModels.current?.takeIf { held.waitsForModel && "phonon" in it.facts?.names.orEmpty() }
    Box(Modifier.fillMaxWidth().padding(horizontal = 16.dp, vertical = 8.dp), contentAlignment = Alignment.Center) {
        Surface(
            modifier = Modifier.widthIn(max = 480.dp),
            shape = MaterialTheme.shapes.large,
            shadowElevation = 3.dp,
        ) {
            Column(Modifier.fillMaxWidth().padding(horizontal = 16.dp, vertical = 8.dp), Arrangement.spacedBy(8.dp)) {
                if (voices != null) ModelRow("phonon", voices, forPlayback = true)
                WaitingRecording(held)
                for (message in held.messages(offeringVoices = voices != null)) Text(
                    message.text,
                    color = if (message.isFailure) MaterialTheme.colorScheme.error else MaterialTheme.colorScheme.onSurface,
                    style = MaterialTheme.typography.bodyMedium,
                    maxLines = 2,
                    overflow = TextOverflow.Ellipsis,
                )
            }
        }
    }
}

/** Asks before Next or Previous leaves a chapter the user is in, in the reader where the button is. */
@Composable
fun AsksToLeaveChapter(playback: ReaderPlayback) {
    val question = LocalLibrary.current.player.held.question?.takeIf { it.from == ButtonSource.Reader(playback.id) } ?: return
    val isBack = question.direction == PlayDirection.BACKWARD
    AlertDialog(
        onDismissRequest = { playback.press(PlayerButton.Decline) },
        confirmButton = {
            TextButton({ playback.press(PlayerButton.Confirm) }) { Text(if (isBack) "Previous chapter" else "Next chapter") }
        },
        dismissButton = { TextButton({ playback.press(PlayerButton.Decline) }) { Text("Stay here") } },
        title = { Text(if (isBack) "Go to the start of the previous chapter?" else "Go to the start of the next chapter?") },
    )
}

/** Whether the mini player is there: something plays that the screen does not show. `shown` is the entry whose player it does. */
fun HeldEntry.hasMiniPlayer(shown: String?) = entry != null && !isPreview && entry != shown

/** What plays, on screens that do not show it. A tap opens its text. */
@Composable
fun MiniPlayer(open: (Opening) -> Unit) {
    val library = LocalLibrary.current
    val scope = rememberCoroutineScope()
    val held = library.player.held
    val folder = library.folders?.find { it.id == held.folder }
    fun press(button: PlayerButton) = library.player.press(button, ButtonSource.MiniPlayer)
    fun show() {
        val entry = held.entry ?: return
        scope.launch { library.attempt { open(Opening.of(library.ask { it.entry(entry) }, Opening.Place.Saved)) } }
    }
    Surface(tonalElevation = 3.dp) {
        Row(
            Modifier.fillMaxWidth().navigationBarsPadding().clickable(onClickLabel = "Open the text", onClick = ::show)
                .padding(horizontal = 16.dp, vertical = 8.dp),
            Arrangement.spacedBy(12.dp),
            Alignment.CenterVertically,
        ) {
            Cover(folder?.cover, 44.dp)
            Column(Modifier.weight(1f)) {
                Text(held.title, style = MaterialTheme.typography.titleSmall, maxLines = 1, overflow = TextOverflow.Ellipsis)
                val quiet = MaterialTheme.colorScheme.onSurfaceVariant
                if (folder != null) {
                    Text(folder.name, color = quiet, style = MaterialTheme.typography.bodySmall, maxLines = 1, overflow = TextOverflow.Ellipsis)
                }
                if (held.state == PlayerState.Finished) Text("Finished", color = quiet, style = MaterialTheme.typography.bodySmall)
                if (held.preparesSpeech) Text("Preparing speech…", color = quiet, style = MaterialTheme.typography.bodySmall)
            }
            when (held.state) {
                is PlayerState.Failed, PlayerState.Finished, PlayerState.Idle -> {}
                PlayerState.Preparing -> Box(Modifier.size(56.dp), Alignment.Center) { CircularProgressIndicator(Modifier.size(24.dp), color = koroAccent) }
                PlayerState.Playing, PlayerState.Paused, is PlayerState.Waiting ->
                    if (held.isWanted) Button("Pause", R.drawable.pause, 32.dp) { press(PlayerButton.Pause) }
                    else Button("Play", R.drawable.play, 32.dp) { press(PlayerButton.Play) }
            }
            Button("Close", R.drawable.close, 24.dp) { press(PlayerButton.Close) }
        }
    }
}
