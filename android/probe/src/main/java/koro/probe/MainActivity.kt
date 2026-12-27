package koro.probe

import android.app.Activity
import android.media.AudioAttributes
import android.media.AudioFormat
import android.media.AudioTrack
import android.os.Bundle
import android.util.Log
import android.view.WindowManager
import android.widget.ScrollView
import android.widget.TextView
import java.io.File
import java.nio.ByteBuffer
import java.util.concurrent.LinkedBlockingQueue
import kotlin.concurrent.thread
import uniffi.koro.Aligner
import uniffi.koro.AlignmentListener
import uniffi.koro.CoreException
import uniffi.koro.Phonon
import uniffi.koro.SpeechListener
import uniffi.koro.TimedWord

/** Runs the core once and writes what it measures on the screen and to the log. scripts/run-android.sh starts it. */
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

    private fun speak(files: File) {
        val text = File(files, "chapter.txt").readText()
        var start = System.nanoTime()
        fun seconds() = (System.nanoTime() - start) / 1e9
        val phonon = Phonon(File(files, "phonon").path)
        say("phonon loaded in %.2f s".format(seconds()))

        val player = Player()
        start = System.nanoTime()
        var bytes = 0L
        var blocks = 0
        var words = 0
        var wrong = 0
        var stopped = 0L
        val listener = object : SpeechListener {
            override fun sound(samples: ByteArray): Boolean {
                if (blocks == 0) say("first sound after %.2f s".format(seconds()))
                blocks += 1
                bytes += samples.size
                player.add(samples)
                // Stops from inside the call, which must come back at once.
                if (seconds() < 25) return true
                stopped = System.nanoTime()
                return false
            }

            override fun group(end: UInt, words_: List<TimedWord>): Boolean {
                words += words_.size
                wrong += words_.count { word ->
                    text.substring(word.startOffset.toInt(), word.endOffset.toInt()).any { it.isWhitespace() }
                        && word.end <= word.start
                }
                return true
            }
        }
        phonon.speak(text, "Zoey", 0f, listener)
        say("stopped, back after %.3f s".format((System.nanoTime() - stopped) / 1e9))
        val made = bytes / 4 / 24000.0
        say("%.1f s of sound, %.2fx, %d blocks, %d words, %d wrong".format(made, made / seconds(), blocks, words, wrong))
        say("waited for sound ${player.finish()} times")
        phonon.destroy()
        memory()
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

/** Plays sound from a queue, so that the core never waits for the playback. */
private class Player {
    private val queue = LinkedBlockingQueue<ByteArray>()
    @Volatile private var ended = false
    private var waits = 0
    private val track = AudioTrack.Builder()
        .setAudioAttributes(AudioAttributes.Builder().setUsage(AudioAttributes.USAGE_MEDIA).build())
        .setAudioFormat(
            AudioFormat.Builder().setEncoding(AudioFormat.ENCODING_PCM_FLOAT).setSampleRate(24000)
                .setChannelMask(AudioFormat.CHANNEL_OUT_MONO).build())
        .setTransferMode(AudioTrack.MODE_STREAM)
        .build()
    private val worker = thread {
        track.play()
        var first = true
        while (!ended) {
            val block = queue.poll() ?: run {
                if (!first) waits += 1
                queue.take()
            }
            first = false
            track.write(ByteBuffer.wrap(block), block.size, AudioTrack.WRITE_BLOCKING)
        }
        track.release()
    }

    fun add(block: ByteArray) { queue.add(block) }

    /** Stops, and says how often the queue was empty. */
    fun finish(): Int {
        ended = true
        queue.add(ByteArray(0))
        worker.join()
        return waits
    }
}
