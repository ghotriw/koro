package koro

import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import java.io.File
import java.io.IOException
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import uniffi.koro.KoroWorkInterface
import uniffi.koro.LibraryException
import uniffi.koro.RecordingFormat

/** The audio that is being made, for the screens. The core decides which is next; this gives it a thread, and calls it whenever there can be something
 * to do. All of it is on the main thread but the calls of the core. */
class WorkModel(
    private val free: () -> ULong,
    private val scope: CoroutineScope,
    private val io: CoroutineDispatcher,
    /** Told what went wrong with the library. A job that fails says so itself. */
    private val failed: (String) -> Unit,
    private val core: suspend () -> KoroWorkInterface?,
) {
    data class Progress(val entry: String, val percent: Int)

    /** Grows with every change of a job, and a screen asks again. */
    var revision by mutableIntStateOf(0)
        private set
    /** What is being made at this moment. */
    var progress by mutableStateOf<Progress?>(null)
        private set
    /** The entries whose recordings are being copied. */
    var copying by mutableStateOf(setOf<String>())
        private set
    private var isWorking = false
    /** Something came since the last call began. */
    private var isDue = false
    /** The model takes much memory, and goes a while after the last call. */
    private var unloading: Job? = null

    /** A job, or the models that speak: a screen shows both, and there can be something to do. */
    fun changed() {
        revision += 1
        wake()
    }

    /** There can be something to do: a job, a model, or nobody listens any more. */
    fun wake() {
        isDue = true
        if (isWorking) return
        isWorking = true
        unloading?.cancel()
        scope.launch {
            val core = core() ?: return@launch
            while (isDue) {
                isDue = false
                work(core)
            }
            isWorking = false
            unloading = scope.launch {
                delay(60_000)
                withContext(io) { core.unloadModel() }
            }
        }
    }

    private suspend fun work(core: KoroWorkInterface) {
        val tools = SystemTools(free) { entry, percent ->
            // One that comes after its call is of no interest.
            scope.launch { if (isWorking) progress = Progress(entry, percent) }
        }
        try {
            while (withContext(io) { core.work(tools) }) Unit
        } catch (error: LibraryException) {
            failed(error.toString())
        } catch (error: IOException) {
            failed(error.message ?: "$error")
        }
        progress = null
    }

    /** Asks the core for something to show. It waits until the library is open. Changes go through `LibraryModel.changeJobs`. */
    suspend fun <T> ask(work: (KoroWorkInterface) -> T): T = call(io, work)

    /** Gives the entry a recording: `fetch` puts it into `copy` and says its name. It takes as long as the file is large, so it is none of the changes that
     * wait for each other. */
    suspend fun chooseFile(entry: String, format: RecordingFormat, copy: File, fetch: (File) -> String?) {
        copying += entry
        try {
            val name = withContext(io) { fetch(copy) }
            ask { it.chooseFile(entry, copy.path, name ?: "Recording", format, free()) }
        } finally {
            copy.delete()
            copying -= entry
        }
    }

    suspend fun <T> call(dispatcher: CoroutineDispatcher, work: (KoroWorkInterface) -> T): T {
        val core = checkNotNull(core()) { "There is no work here" }
        return withContext(dispatcher) { work(core) }
    }
}
