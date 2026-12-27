package koro

import android.content.Context
import android.net.Uri
import android.provider.OpenableColumns
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import java.io.File
import java.io.IOException
import java.util.UUID
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import uniffi.koro.Changes
import uniffi.koro.Folder
import uniffi.koro.ImportListener
import uniffi.koro.ImportRequest
import uniffi.koro.ImportStep
import uniffi.koro.KoroLibrary
import uniffi.koro.LibraryException
import uniffi.koro.LibraryObserver

/** The library for the screens. Every call to the core is made off the main thread. */
object LibraryModel {
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main)
    private val library = CompletableDeferred<KoroLibrary>()
    /** One change at a time, in the order they were asked for: of two places the later one stays. */
    private val changes = Dispatchers.IO.limitedParallelism(1)
    private lateinit var context: Context
    private var isOpening = false

    /** Why the library could not be opened. */
    var failure by mutableStateOf<LibraryException?>(null)
        private set

    /** None until the library was read. */
    var folders by mutableStateOf<List<Folder>?>(null)
        private set
    /** Grows with every change that lists show. */
    var revision by mutableIntStateOf(0)
        private set
    /** The import that runs: what it does and its share. */
    var import by mutableStateOf<Pair<String, Float>?>(null)
        private set
    var problem by mutableStateOf<String?>(null)

    /** Opens the library. After a failure it can be called again. */
    fun open(context: Context, startOver: Boolean = false) {
        if (isOpening || library.isCompleted) return
        isOpening = true
        failure = null
        this.context = context
        scope.launch {
            try {
                val path = File(context.filesDir, "library").path
                val opened = withContext(Dispatchers.IO) {
                    if (startOver) KoroLibrary.startOver(path) else KoroLibrary.open(path)
                }
                opened.setObserver(object : LibraryObserver {
                    // On the thread of the call that made the change.
                    override fun changed(changes: Changes) {
                        scope.launch { refresh() }
                    }
                })
                library.complete(opened)
                refresh()
            } catch (error: LibraryException) {
                failure = error
            } finally {
                isOpening = false
            }
        }
    }

    /** Runs `work` off the main thread. It waits until the library is open. */
    suspend fun <T> ask(work: (KoroLibrary) -> T): T = on(Dispatchers.IO, work)

    /** As `ask`, after every change that was asked for before. */
    suspend fun <T> askInOrder(work: (KoroLibrary) -> T): T = on(changes, work)

    private suspend fun <T> on(dispatcher: CoroutineDispatcher, work: (KoroLibrary) -> T): T {
        val library = library.await()
        return withContext(dispatcher) { work(library) }
    }

    /** Runs `work` after the changes asked for before. It outlives the screen that asked, and shows why it failed. */
    fun change(failed: () -> Unit = {}, work: (KoroLibrary) -> Unit) {
        scope.launch { if (!attempt { askInOrder(work) }) failed() }
    }

    private suspend fun refresh() {
        attempt { folders = ask { it.folders() } }
        revision += 1
    }

    /** Says whether `work` was done; if not, shows why. */
    suspend fun attempt(work: suspend () -> Unit): Boolean {
        try {
            work()
            return true
        } catch (_: LibraryException.Cancelled) {
        } catch (error: LibraryException) {
            problem = error.toString()
        } catch (error: IOException) {
            problem = error.message
        }
        return false
    }

    fun importBook(uri: Uri, parent: String?) {
        if (import != null) return
        import = "Copying" to 0f
        scope.launch {
            // The core reads files, and a document of another app is none.
            val copy = File(context.cacheDir, "${UUID.randomUUID()}.epub")
            try {
                attempt {
                    val name = withContext(Dispatchers.IO) { fetch(uri, copy) }
                    val request = ImportRequest(copy.path, name, parent, null)
                    val started = System.nanoTime()
                    val outcome = ask { it.importBook(request, Listener()) }
                    log("imported ${outcome.title}, ${outcome.chapterCount} chapters", started)
                }
            } finally {
                copy.delete()
                import = null
            }
        }
    }

    /** Copies a document of another app and returns its name. Both can take long, and the other app can refuse. */
    private fun fetch(uri: Uri, copy: File): String? {
        try {
            val source = context.contentResolver.openInputStream(uri) ?: throw IOException("The file cannot be read")
            source.use { from -> copy.outputStream().use(from::copyTo) }
            return name(uri)
        } catch (error: RuntimeException) {
            // Such as a SecurityException, when there is no right to read it.
            throw IOException("The file cannot be read", error)
        }
    }

    private fun name(uri: Uri): String? =
        if (uri.scheme != "content") uri.lastPathSegment
        else context.contentResolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME), null, null, null)?.use {
            if (it.moveToFirst()) it.getString(0) else null
        }

    private class Listener : ImportListener {
        override fun progress(step: ImportStep, share: Double): Boolean {
            val text = when (step) {
                ImportStep.COPYING -> "Copying"
                ImportStep.READING -> "Reading the book"
                ImportStep.SAVING_IMAGES -> "Saving images"
                ImportStep.SAVING -> "Saving"
            }
            scope.launch { if (import != null) import = text to share.toFloat() }
            return true
        }

        override fun cover(image: String): ByteArray? = makeCover(image)
    }
}

/** Says how long something took since `started`, in `System.nanoTime`. */
fun log(what: String, started: Long) {
    android.util.Log.i("Koro", "$what in ${(System.nanoTime() - started) / 1_000_000} ms")
}
