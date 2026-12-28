package koro

import android.app.ActivityManager
import android.app.ActivityManager.RunningServiceInfo
import android.content.Context
import android.content.ContextWrapper
import android.content.Intent
import android.graphics.BitmapFactory
import androidx.annotation.OptIn
import androidx.media3.common.C
import androidx.media3.common.Player
import androidx.media3.common.util.UnstableApi
import androidx.media3.session.MediaController
import androidx.media3.session.MediaSession
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.TimeUnit
import koro.NowPlaying.Progress
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import uniffi.koro.PlayerButton
import uniffi.koro.SeekTarget

/** What a controller sees of the player and does with it, such as the lock screen. */
@OptIn(UnstableApi::class)
@RunWith(AndroidJUnit4::class)
class SessionTest {
    private val instrumentation = InstrumentationRegistry.getInstrumentation()!!
    private val context = instrumentation.targetContext
    /** Where the player starts no service. */
    private val alone = object : ContextWrapper(context) {
        override fun startService(service: Intent?) = null.also { starts += 1 }
        override fun stopService(name: Intent?) = false
    }
    private var starts = 0
    private val pressed = CopyOnWriteArrayList<PlayerButton>()
    private val player = main { SessionPlayer(alone, { pressed += it }, { it() }) }
    private val session: MediaSession = main { sessionOf(context, player, "test") }
    private val controller: MediaController =
        main { MediaController.Builder(context, session.token).buildAsync() }.get(5, TimeUnit.SECONDS)

    private val speech = NowPlaying.Content(
        "a", "Chapter", "Emma", null, null, Progress.PLAYING, 1.5, canSeek = false, canSkip = true, canGoNext = true, canGoPrevious = false)
    private val file = speech.copy(entry = "b", duration = 100.0, canSeek = true)

    private fun <T> main(work: () -> T): T {
        var result: Result<T>? = null
        instrumentation.runOnMainSync { result = runCatching(work) }
        return result!!.getOrThrow()
    }
    private fun show(content: NowPlaying.Content, seconds: Double? = null, jumps: Boolean = false) =
        main { player.show(content, seconds, jumps) }
    private fun waitUntil(what: String, matches: () -> Boolean) {
        repeat(500) { if (main(matches)) return else Thread.sleep(10) }
        throw AssertionError(what)
    }

    @After fun end() = main {
        controller.release()
        session.release()
        player.withdraw()
    }

    @Test fun eachButtonIsItsEvent() {
        show(file)
        waitUntil("all is there") { controller.isCommandAvailable(Player.COMMAND_SEEK_IN_CURRENT_MEDIA_ITEM) }
        main {
            controller.pause()
            controller.play()
            controller.seekBack()
            controller.seekForward()
            controller.seekToNext()
            controller.seekTo(5000)
        }
        val seek = PlayerButton.Seek("b", SeekTarget.Seconds(5.0))
        val expected =
            listOf(PlayerButton.Pause, PlayerButton.Play, PlayerButton.Skip(-10.0), PlayerButton.Skip(10.0), PlayerButton.Next, seek)
        waitUntil("$pressed") { pressed == expected }
        show(file.copy(canGoPrevious = true))
        waitUntil("it can go back") { controller.isCommandAvailable(Player.COMMAND_SEEK_TO_PREVIOUS) }
        main { controller.seekToPrevious() }
        waitUntil("$pressed") { pressed.last() == PlayerButton.Previous }
    }

    @Test fun oneSessionGoesFromAFileToSpeech() {
        show(file, 40.0)
        waitUntil("the file") { controller.duration == 100_000L && controller.isPlaying && controller.currentPosition >= 40_000 }
        assertEquals(1.5f, main { controller.playbackParameters.speed })
        show(file.copy(progress = Progress.PREPARING), 40.0)
        waitUntil("the time stands") { controller.playbackState == Player.STATE_BUFFERING && controller.playWhenReady }
        show(speech.copy(progress = Progress.PREPARING, folder = "Preparing speech… · Emma"))
        waitUntil("the button is Pause") { controller.playbackState == Player.STATE_READY && controller.playWhenReady }
        main {
            assertEquals(C.TIME_UNSET, controller.duration)
            assertEquals(false, controller.isCommandAvailable(Player.COMMAND_SEEK_IN_CURRENT_MEDIA_ITEM))
            assertEquals(false, controller.isCommandAvailable(Player.COMMAND_SEEK_TO_PREVIOUS))
        }
        show(speech)
        waitUntil("it speaks") { controller.isPlaying && "${controller.mediaMetadata.artist}" == "Emma" }
        show(speech.copy(progress = Progress.PAUSED))
        waitUntil("it is paused") { !controller.playWhenReady && controller.playbackState == Player.STATE_READY }
        main { assertEquals("Chapter" to "Emma", controller.mediaMetadata.let { "${it.title}" to "${it.artist}" }) }
    }

    /** Less than a second, which Media3 by itself would not tell. */
    @Test fun aTimeThatStraysIsTold() {
        show(file.copy(progress = Progress.PAUSED), 40.0)
        waitUntil("the file") { controller.currentPosition == 40_000L }
        show(file.copy(progress = Progress.PAUSED), 40.6, jumps = true)
        waitUntil("the new time") { controller.currentPosition == 40_600L }
    }

    /** What the first Play leads to can be waiting, and the lock screen says for what. */
    @Test fun theServiceIsThereFromTheFirstPlayAlsoWhenThatWaits() {
        val waits = speech.copy(progress = Progress.PAUSED, folder = "The voice is not on this device yet · Emma")
        show(waits)
        assertEquals(1, starts)
        show(waits.copy(title = "Other"))
        assertEquals("a pause does not bring it back", 1, starts)
    }

    /** Without that the system gives no focus once the app is not in front. */
    @Test fun theServiceComesToTheForegroundAndGoes() {
        val app = context.applicationContext as KoroApp
        val shown = main { app.sessionPlayer }
        main { shown.show(speech, null, false) }
        try {
            waitUntil("in the foreground") { service()?.foreground == true }
            main { shown.show(speech.copy(progress = Progress.PAUSED), null, false) }
            Thread.sleep(1000)
            assertEquals("for ten minutes more", true, service()?.foreground)
        } finally {
            main { shown.withdraw() }
        }
        waitUntil("it is gone") { service() == null }
    }

    @Suppress("DEPRECATION") // Of its own services an app may still ask.
    private fun service(): RunningServiceInfo? =
        (context.getSystemService(Context.ACTIVITY_SERVICE) as ActivityManager).getRunningServices(10)
            .find { it.service.className == PlaybackService::class.java.name }

    @Test fun artIsDrawnWhereThereIsNoCover() {
        val bytes = drawCover("05 - Emma")
        val image = BitmapFactory.decodeByteArray(bytes, 0, bytes.size)
        assertEquals(320 to 320, image.width to image.height)
        assertTrue("${bytes.size}", bytes.size < 200_000)
    }
}
