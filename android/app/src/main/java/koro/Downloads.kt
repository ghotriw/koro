package koro

import android.app.DownloadManager
import android.content.Context
import android.net.Uri
import androidx.core.content.edit
import java.io.File
import java.io.IOException
import java.util.UUID

/** A file that the system loads for a model, or has loaded. */
class Download(val id: Long, val model: String, val url: String, val state: State) {
    sealed interface State {
        /** `waits`: there is no network, or not the right one. The system goes on by itself. */
        data class Running(val bytes: ULong, val waits: Boolean) : State
        data class Here(val file: File) : State
        data class Failed(val reason: String) : State
    }
}

/** Loads files, also while the app is not there. It knows no rule. `all` and `start` throw `IOException`. One thread at a time calls it. */
interface Downloads {
    /** Those that were not removed, also of an earlier run of the app. One that the user cancelled in the notification is gone. */
    fun all(): List<Download>
    fun start(model: String, url: String)
    /** Ends it and deletes what came, unless somebody has moved that away. If the system cannot do it now, `all` does later. */
    fun remove(id: Long)
    /** As `remove` for all of a model, also when the system's downloads are turned off: `all` ends them once they are on again. */
    fun forget(model: String)
}

/** The `DownloadManager` of the system. It shows a notification while it loads, and waits for a network by itself. */
class SystemDownloads(context: Context) : Downloads {
    private val manager = context.getSystemService(DownloadManager::class.java)
    /** It can write only into a folder of the app that is on the shared storage. */
    private val folder = context.getExternalFilesDir("Downloads")
    /** What each number is: its model, address and file. The system would change the address after a redirection. */
    private val notes = context.getSharedPreferences("downloads", Context.MODE_PRIVATE)

    override fun all(): List<Download> = attempt {
        val found = mutableListOf<Download>()
        val cursor = manager.query(DownloadManager.Query()) ?: throw IOException(OFF)
        cursor.use {
            fun number(column: String) = it.getLong(it.getColumnIndexOrThrow(column))
            while (it.moveToNext()) {
                val id = number(DownloadManager.COLUMN_ID)
                val note = notes.getString("$id", null)?.split('\n')
                if (note == null) {
                    // The app ended before it was noted, or it was forgotten.
                    manager.remove(id)
                    continue
                }
                val (model, url, path) = note
                val reason = number(DownloadManager.COLUMN_REASON).toInt()
                val state = when (number(DownloadManager.COLUMN_STATUS).toInt()) {
                    DownloadManager.STATUS_SUCCESSFUL -> Download.State.Here(File(path))
                    DownloadManager.STATUS_FAILED -> Download.State.Failed(failure(reason))
                    else -> {
                        val bytes = number(DownloadManager.COLUMN_BYTES_DOWNLOADED_SO_FAR).coerceAtLeast(0)
                        val waits = number(DownloadManager.COLUMN_STATUS).toInt() == DownloadManager.STATUS_PAUSED &&
                            (reason == DownloadManager.PAUSED_WAITING_FOR_NETWORK || reason == DownloadManager.PAUSED_QUEUED_FOR_WIFI)
                        Download.State.Running(bytes.toULong(), waits)
                    }
                }
                found += Download(id, model, url, state)
            }
        }
        val gone = notes.all.keys - found.map { "${it.id}" }.toSet()
        for (id in gone) drop(id)
        // Those of the ones that are gone, also what the system has still written while it ended one.
        val kept = notes.all.values.map { "$it".substringAfterLast('\n') }.toSet()
        for (file in folder?.listFiles().orEmpty()) if (file.path !in kept) file.delete()
        found
    }

    override fun start(model: String, url: String): Unit = attempt {
        val file = File(folder ?: throw IOException("The storage of the phone is not there."), UUID.randomUUID().toString())
        val request = DownloadManager.Request(Uri.parse(url)).setTitle("Koro: ${modelTitle(model)}").setDestinationUri(Uri.fromFile(file))
        val id = manager.enqueue(request)
        notes.edit(commit = true) { putString("$id", "$model\n$url\n${file.path}") }
    }

    override fun remove(id: Long) {
        // Without its note `all` removes it, if that cannot be done now.
        val file = drop("$id")
        try { attempt { manager.remove(id) } } catch (_: IOException) {}
        // Not before: the system would make it again.
        file?.delete()
    }

    override fun forget(model: String) {
        for ((id, note) in notes.all) if ("$note".substringBefore('\n') == model) drop(id)?.delete()
    }

    /** Drops a note, and says which file it named. */
    private fun drop(id: String): File? {
        val note = notes.getString(id, null)
        notes.edit(commit = true) { remove(id) }
        return note?.let { File(it.substringAfterLast('\n')) }
    }

    /** Where the user has turned the system's app for downloads off, its calls throw one of these. */
    private fun <T> attempt(work: () -> T): T = try {
        work()
    } catch (error: IllegalArgumentException) {
        throw IOException(OFF, error)
    } catch (error: IllegalStateException) {
        throw IOException(OFF, error)
    } catch (error: SecurityException) {
        throw IOException(OFF, error)
    }

    private fun failure(reason: Int) = when (reason) {
        in 400..599 -> "The server answered $reason."
        DownloadManager.ERROR_INSUFFICIENT_SPACE -> "There is not enough free space."
        else -> "The download failed ($reason)."
    }

    private companion object { const val OFF = "The Download Manager of the system does not work. Is it turned off?" }
}
