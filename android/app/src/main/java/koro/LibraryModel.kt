package koro

import android.content.Context
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.compose.runtime.staticCompositionLocalOf
import java.io.File
import java.io.IOException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import uniffi.koro.Changes
import uniffi.koro.Folder
import uniffi.koro.KoroLibrary
import uniffi.koro.KoroLibraryInterface
import uniffi.koro.LibraryException
import uniffi.koro.LibraryObserver

/** The library of the app, for the screens. */
val LocalLibrary = staticCompositionLocalOf<LibraryModel> { error("There is no library here") }

/** Makes a library ready in a folder. */
interface LibrarySource {
    fun open(): KoroLibraryInterface
    /** Deletes what is there first. */
    fun startOver(): KoroLibraryInterface
}

class LibraryFolder(context: Context) : LibrarySource {
    private val path = File(context.filesDir, "library").path
    override fun open() = KoroLibrary.open(path)
    override fun startOver() = KoroLibrary.startOver(path)
}

/**
 * The library for the screens. There is one in the process: a folder is opened once. All the screens show are copies; after
 * a change they ask again. Every call to the core is made on `io`, and `scope` is of the main thread.
 */
class LibraryModel(
    private val source: LibrarySource,
    private val scope: CoroutineScope,
    private val io: CoroutineDispatcher = Dispatchers.IO,
) {
    private val library = CompletableDeferred<KoroLibraryInterface>()
    /** One change at a time, in the order they were asked for: of two places the later one stays. */
    private val changes = io.limitedParallelism(1)
    private var isOpening = false
    private var isRefreshing = false
    private var isStale = false

    /** Why the library could not be opened. */
    var failure by mutableStateOf<LibraryException?>(null)
        private set

    /** Every folder, each before what is in it; none until the library was read. */
    var folders by mutableStateOf<List<Folder>?>(null)
        private set
    /** Grows with every change. The place of the user is saved all the time, so a screen that does not show it must not look
     * at this. */
    var revision by mutableIntStateOf(0)
        private set
    /** Entries were added, moved or deleted, or have another title or text. */
    var entryRevision by mutableIntStateOf(0)
        private set
    /** There are other notes, or they have other places. */
    var noteRevision by mutableIntStateOf(0)
        private set
    /** What the user has to be told, such as why a change was not made. */
    var problem by mutableStateOf<String?>(null)

    /** Opens the library. After a failure it can be called again. */
    fun open(startOver: Boolean = false) {
        if (isOpening || library.isCompleted) return
        isOpening = true
        failure = null
        scope.launch {
            try {
                val opened = withContext(io) { if (startOver) source.startOver() else source.open() }
                opened.setObserver(object : LibraryObserver {
                    // On the thread of the call that made the change.
                    override fun changed(changes: Changes) {
                        scope.launch { noteChanges(changes) }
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

    private suspend fun noteChanges(changes: Changes) {
        if (changes.entries.isNotEmpty()) entryRevision += 1
        if (changes.notes.isNotEmpty()) noteRevision += 1
        revision += 1
        if (changes.folders.isNotEmpty() || changes.folderPlaces.isNotEmpty()) refresh()
    }

    /** Reads the folders again. Changes that come meanwhile are read together, once more, so that the last answer is the newest. */
    private suspend fun refresh() {
        isStale = true
        if (isRefreshing) return
        isRefreshing = true
        try {
            while (isStale) {
                isStale = false
                attempt { folders = ask { it.folders() } }
            }
        } finally {
            isRefreshing = false
        }
    }

    /** Asks the core for something to show. It waits until the library is open. */
    suspend fun <T> ask(work: (KoroLibraryInterface) -> T): T = call(io, work)

    /** As `ask`, after every change that was asked for before. */
    suspend fun <T> askInOrder(work: (KoroLibraryInterface) -> T): T = call(changes, work)

    private suspend fun <T> call(dispatcher: CoroutineDispatcher, work: (KoroLibraryInterface) -> T): T {
        val library = library.await()
        return withContext(dispatcher) { work(library) }
    }

    /** Makes a change. It outlives the screen that asked for it, and shows why it failed. */
    fun change(failed: () -> Unit = {}, work: (KoroLibraryInterface) -> Unit) {
        // It waits in line before this returns, so that the order is that of the calls.
        scope.launch(start = CoroutineStart.UNDISPATCHED) { if (!attempt { askInOrder(work) }) failed() }
    }

    /** Says whether `work` was done; if not, shows why. Once the caller is cancelled nobody wants to know: a later question was
     * asked instead, or the screen is gone. */
    suspend fun attempt(work: suspend () -> Unit): Boolean {
        try {
            work()
            return true
        } catch (_: LibraryException.Cancelled) {
        } catch (error: LibraryException) {
            currentCoroutineContext().ensureActive()
            problem = error.toString()
        } catch (error: IOException) {
            currentCoroutineContext().ensureActive()
            problem = error.message
        }
        return false
    }
}

/** Says how long something took since `started`, in `System.nanoTime`. */
fun log(what: String, started: Long) {
    android.util.Log.i("Koro", "$what in ${(System.nanoTime() - started) / 1_000_000} ms")
}
