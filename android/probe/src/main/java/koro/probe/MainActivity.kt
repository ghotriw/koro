package koro.probe

import android.app.Activity
import android.os.Bundle
import android.util.Log
import android.view.WindowManager
import android.widget.ScrollView
import android.widget.TextView
import java.io.File
import java.util.concurrent.Executors
import kotlin.concurrent.thread
import uniffi.koro.Aligner
import uniffi.koro.AlignmentListener
import uniffi.koro.ButtonSource
import uniffi.koro.CoreException
import uniffi.koro.FolderProperties
import uniffi.koro.KoroLibrary
import uniffi.koro.KoroModels
import uniffi.koro.KoroPlayer
import uniffi.koro.PlayerAction
import uniffi.koro.PlayerButton
import uniffi.koro.PlayerEvent
import uniffi.koro.ReaderEvent
import uniffi.koro.SoundReport
import uniffi.koro.Speech
import uniffi.koro.SpeechSound
import uniffi.koro.TextPlace

/** Runs the core once and writes what it measures on the screen and to the log. scripts/probe/run-android.sh starts it. */
class MainActivity : Activity() {
    private lateinit var report: TextView

    override fun onCreate(state: Bundle?) {
        super.onCreate(state)
        window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
        report = TextView(this).apply { setPadding(40, 120, 40, 40) }
        setContentView(ScrollView(this).apply { addView(report) })
        if (state != null) return
        // The core takes its number of threads from here, once. Four is the best on a phone with four fast cores.
        android.system.Os.setenv("RAYON_NUM_THREADS", "4", true)
        val files = getExternalFilesDir(null)!!
        thread {
            try {
                speak(files)
                align(files)
                say("DONE")
            } catch (error: Throwable) {
                say("FAILED $error")
            }
        }
    }

    private fun say(line: String) {
        Log.i("KoroProbe", line)
        runOnUiThread { report.append(line + "\n") }
    }

    /** The player of the core speaks a chapter. Its sound is measured, not played. */
    private fun speak(files: File) {
        val folder = File(cacheDir, "library").apply { deleteRecursively() }
        val speaking = Speaking(files, folder)
        try {
            say("first sound with the loading of the model after %.2f s".format(speaking.jump(0.0)))
            say("a jump while it speaks: %.2f s".format(speaking.jump(0.5)))
            say(speaking.waitForMake())
            say("a jump while it rests: %.2f s".format(speaking.jump(0.75)))
            speaking.waitForMake()
            say("the start of the chapter: %.2f s".format(speaking.jump(0.0)))
            say("a pause: back after %.2f s".format(speaking.pause()))
            memory()
            say("the model is gone: ${speaking.player.unloadModel()}")
            memory()
        } finally {
            speaking.end()
        }
    }

    private fun align(files: File) {
        var start = System.nanoTime()
        fun seconds() = (System.nanoTime() - start) / 1e9
        val aligner = Aligner(File(files, "conformer.onnx").path)
        say("aligner loaded in %.2f s".format(seconds()))
        val recording = File(files, "short.mp3").path
        val text = File(files, "short.txt").readText()
        start = System.nanoTime()
        var reports = 0
        val words = aligner.align(recording, text, object : AlignmentListener {
            override fun heard(seconds: Double): Boolean { reports += 1; return true }
        })
        say("aligned ${words.size} words, ${words.count { it.spoken }} spoken, in %.1f s, $reports reports".format(seconds()))
        words.take(3).forEach {
            val place = text.substring(it.word.startOffset.toInt(), it.word.endOffset.toInt())
            say("  %.2f %.2f %s".format(it.word.start, it.word.end, place))
        }
        val chapter = File(files, "chapter.txt").readText()
        start = System.nanoTime()
        val all = aligner.align(File(files, "chapter.mp3").path, chapter, object : AlignmentListener {
            override fun heard(seconds: Double) = true
        })
        say("chapter: ${all.size} words, ${all.count { it.spoken }} spoken, in %.1f s".format(seconds()))
        try {
            aligner.align(recording, text, object : AlignmentListener {
                override fun heard(seconds: Double) = false
            })
            say("NOT cancelled")
        } catch (cancelled: CoreException.Cancelled) {
            say("alignment cancelled")
        }
        aligner.destroy()
        memory()
    }

    private fun memory() {
        File("/proc/self/status").readLines().filter { it.startsWith("VmHWM") || it.startsWith("Rss") }.forEach(::say)
    }
}

/** What the app does for speech, but for the sound: it carries out the commands of the player and takes what is made. */
private class Speaking(files: File, private val folder: File) {
    private val library = KoroLibrary.open(folder.path)
    private val entry = library.entry(
        library.addEntry(
            library.addFolder(FolderProperties("Probe", "book", false), null, null), "Chapter",
            File(files, "chapter.txt").readText()))
    val player = KoroPlayer(library, KoroModels(files.path))
    private val makes = Executors.newSingleThreadExecutor()
    @Volatile private var speak = 0uL
    @Volatile private var failure: Throwable? = null

    init {
        handle(PlayerEvent.VoiceChosen(Speech("phonon:Zoey", 1.0)))
        handle(PlayerEvent.Reader(1uL, ReaderEvent.Opened(null, place(0.0), false)))
    }

    private fun place(share: Double) = TextPlace(entry.id, (entry.textLength.toDouble() * share).toUInt(), entry.text)

    private fun handle(event: PlayerEvent) {
        for (command in player.handle(event).commands) {
            when (command.action) {
                is PlayerAction.Speak -> speak = command.number
                is PlayerAction.Make -> makes.execute { make(command.number) }
                else -> Unit
            }
        }
    }

    private fun make(number: ULong) {
        val report = try {
            player.make(number)
            SoundReport.Made
        } catch (error: Throwable) {
            failure = error
            SoundReport.MakeFailed
        }
        handle(PlayerEvent.Sound(number, report))
    }

    private fun since(start: Long) = (System.nanoTime() - start) / 1e9

    /** A word at this share of the text is tapped. Returns the seconds until its sound is there. */
    fun jump(share: Double): Double {
        val start = System.nanoTime()
        handle(PlayerEvent.Reader(1uL, ReaderEvent.WordTapped(place(share))))
        while (true) {
            when (player.take(speak, null, 2_400u)) {
                is SpeechSound.Samples -> return since(start)
                is SpeechSound.NotYet -> Thread.sleep(2)
                // Without a model there is nothing to end, and nothing begins either.
                is SpeechSound.End -> throw failure ?: IllegalStateException("nothing is spoken: is the model there?")
            }
        }
    }

    /** Returns when the engine has made enough, and says how much that is. */
    fun waitForMake(): String {
        val start = System.nanoTime()
        val before = made()
        rest()
        val seconds = made() - before
        return "%.1f s more of sound in %.1f s: %.2fx".format(seconds, since(start), seconds / since(start))
    }

    /** Seconds of sound from where the user is. */
    private fun made(): Double {
        val sound = player.take(speak, null, 24_000u * 600u) as? SpeechSound.Samples ?: return 0.0
        return sound.samples.size / 4 / 24_000.0
    }

    /** Returns when the engine has stopped, and the seconds until then. */
    fun pause(): Double {
        val start = System.nanoTime()
        handle(PlayerEvent.Button(ButtonSource.Reader(1uL), PlayerButton.Pause))
        rest()
        return since(start)
    }

    private fun rest() {
        makes.submit {}.get()
        failure?.let { throw it }
    }

    fun end() {
        makes.shutdown()
        player.destroy()
        library.destroy()
        folder.deleteRecursively()
    }
}
