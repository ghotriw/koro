package koro

import android.content.Context
import android.os.storage.StorageManager
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateMapOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.compose.runtime.staticCompositionLocalOf
import java.io.File
import java.io.IOException
import kotlin.math.abs
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import uniffi.koro.KoroModelsInterface
import uniffi.koro.ModelFile
import uniffi.koro.ModelState
import uniffi.koro.ModelsException
import uniffi.koro.Speech

/** None where a screen is shown without them, as in a test. */
val LocalModels = staticCompositionLocalOf<ModelsModel?> { null }

/**
 * The models on this phone, for the screens. The core says what is missing and checks it; the system loads it, also without the
 * app. So a download that runs is not kept here: it is looked for, and one of an earlier run is gone on with like any other.
 *
 * Every call of the core and of the system is a step in one line, so whatever the user does next comes after what they did before.
 */
class ModelsModel(
    private val downloads: Downloads,
    private val free: () -> ULong,
    private val scope: CoroutineScope,
    io: CoroutineDispatcher = Dispatchers.IO,
    /** Told which engines can speak after a model came or went. */
    private val enginesChanged: (List<String>) -> Unit,
    open: () -> KoroModelsInterface,
) {
    sealed interface Status {
        data class Missing(val size: ULong) : Status
        /** Some files are here, and nothing is being loaded. */
        data class Cancelled(val loaded: ULong, val size: ULong) : Status
        data class Loading(val loaded: ULong, val size: ULong, val perSecond: ULong = 0uL, val waits: Boolean = false) : Status
        data object Checking : Status
        data class Installed(val size: ULong, val isOld: Boolean) : Status
        data class Failed(val reason: String) : Status
    }

    /** What never changes. */
    class Facts(core: KoroModelsInterface) {
        val names = core.names()
        val voices = core.voices()
        /** Those of each voice. */
        val speeds = voices.associate { it.id to core.speeds(it.id) }

        /** The speed of the engine that is meant: the library keeps them in steps of 0.05. */
        fun speed(speech: Speech) = speeds[speech.voice]?.minByOrNull { abs(it - speech.speed) } ?: speech.speed
    }

    var facts by mutableStateOf<Facts?>(null)
        private set
    val statuses = mutableStateMapOf<String, Status>()
    /** Why a model was not deleted. */
    var problem by mutableStateOf<String?>(null)

    private val line = io.limitedParallelism(1)
    /** Used only in the line. */
    private val core by lazy(open)
    private val loads = HashMap<String, Job>()

    init {
        scope.launch {
            val (known, loading) = step {
                val facts = Facts(core)
                val found = try { downloads.all() } catch (_: IOException) { listOf() }
                facts to found.map { it.model }.toSet()
            }
            // With no pause between, or a model that is deleted in it would be loaded again. One that has a status already was
            // loaded or deleted before this.
            for (name in known.names) if (name in statuses) continue else if (name in loading) load(name, isAdopted = true) else launch { refresh(name) }
            facts = known
        }
    }

    // What the user does.

    /** Loads a model, or goes on. */
    fun load(name: String) = load(name, isAdopted = false)

    private fun load(name: String, isAdopted: Boolean) {
        if (name in loads) return
        when (val status = statuses[name]) {
            is Status.Missing -> statuses[name] = Status.Loading(0uL, status.size)
            is Status.Cancelled -> statuses[name] = Status.Loading(status.loaded, status.size)
            else -> statuses[name] = Status.Checking
        }
        loads[name] = scope.launch {
            try {
                if (follow(name, isAdopted)) {
                    loads -= name
                    refresh(name)
                    tellEngines()
                } else {
                    // The user cancelled it in the notification.
                    cancel(name)
                }
            } catch (error: ModelsException) {
                fail(name, error)
            } catch (error: IOException) {
                fail(name, error)
            }
        }
    }

    /** Ends the download. The files that are whole stay; the system cannot keep a part of one. */
    fun cancel(name: String) {
        val load = loads.remove(name) ?: return
        load.cancel()
        statuses[name] = Status.Checking
        scope.launch {
            step { stop(name) }
            refresh(name)
            // The last file can have come.
            tellEngines()
        }
    }

    /** Deletes a model, or what was loaded of it. */
    fun delete(name: String) {
        loads.remove(name)?.cancel()
        statuses[name] = Status.Checking
        scope.launch {
            try {
                step {
                    // What is here can go also when the downloads of the system are turned off.
                    try { for (one in of(name)) downloads.remove(one.id) } catch (_: IOException) { downloads.forget(name) }
                    core.deleteModel(name)
                }
            } catch (error: ModelsException) {
                problem = error.text
            }
            refresh(name)
            tellEngines()
        }
    }

    // The download.

    /** Whether all came. If not, somebody else ended a download. */
    private suspend fun follow(name: String, isAdopted: Boolean): Boolean {
        val (files, size) = step { begin(name, isAdopted) } ?: return false
        val left = files.associateBy { it.url }.toMutableMap()
        val speed = Speed()
        while (left.isNotEmpty()) {
            val seen = step { look(name, left.keys.toSet()) } ?: return false
            left -= seen.came
            val missing = left.values.sumOf { it.size - minOf(seen.bytes[it.url] ?: 0uL, it.size) }
            val loaded = size - minOf(size, missing)
            statuses[name] = Status.Loading(loaded, size, speed.after(loaded), seen.waits)
            if (left.isNotEmpty()) delay(1000)
        }
        return true
    }

    /**
     * Has the system load every file that is missing, and says which those are, with the size of the model. For one of an earlier run
     * nothing new begins: a file that nobody loads was cancelled by the user while the app was not there, and then it is none.
     */
    private fun begin(name: String, isAdopted: Boolean): Pair<List<ModelFile>, ULong>? {
        val (here, others) = of(name).partition { it.state is Download.State.Here }
        // What is wrong with one of them is loaded again, if the user asks for it.
        val wrong = mutableMapOf<String, ModelsException>()
        for (one in here) try { take(one) } catch (error: ModelsException) { wrong[one.url] = error }
        if (isAdopted) for (one in others) (one.state as? Download.State.Failed)?.let { throw IOException(it.reason) }
        val running = others.associate { it.url to it.state }.filterValues { it is Download.State.Running }
        val part = running.values.sumOf { (it as Download.State.Running).bytes }
        val files = core.load(name, free() + part)
        val wanted = files.map { it.url }.toSet()
        // The core can have a file already: the app ended before the system knew that.
        if (isAdopted) wrong.entries.find { it.key in wanted }?.let { throw it.value }
        for (one in others) if (one.url !in wanted || one.url !in running) downloads.remove(one.id)
        if (isAdopted && !running.keys.containsAll(wanted)) return null
        for (url in wanted) if (url !in running) downloads.start(name, url)
        val state = core.state(name)
        return files to if (state is ModelState.Missing) state.size else files.sumOf { it.size }
    }

    private class Seen(val came: Set<String>, val bytes: Map<String, ULong>, val waits: Boolean)

    /** How far these files are. None if one is not loaded any more. */
    private fun look(name: String, urls: Set<String>): Seen? {
        val found = of(name).filter { it.url in urls }
        val came = mutableSetOf<String>()
        val bytes = mutableMapOf<String, ULong>()
        var waits = false
        for (one in found) when (val state = one.state) {
            is Download.State.Here -> { take(one); came += one.url }
            is Download.State.Failed -> throw IOException(state.reason)
            is Download.State.Running -> { bytes[one.url] = state.bytes; waits = waits || state.waits }
        }
        return Seen(came, bytes, waits).takeIf { found.map { it.url }.containsAll(urls) }
    }

    private fun of(name: String) = downloads.all().filter { it.model == name }

    /** Gives a file to the core, which moves it away or deletes it. */
    private fun take(one: Download) {
        try {
            core.arrived(one.model, one.url, (one.state as Download.State.Here).file.path)
        } finally {
            downloads.remove(one.id)
        }
    }

    /** What is whole is kept. */
    private fun stop(name: String) = try {
        for (one in of(name)) {
            if (one.state is Download.State.Here) try { take(one) } catch (_: ModelsException) {} else downloads.remove(one.id)
        }
    } catch (_: IOException) {
        downloads.forget(name)
    }

    private suspend fun fail(name: String, error: Exception) {
        loads -= name
        // Before the step, in which the user can try again.
        statuses[name] = Status.Failed(error.text)
        val state = step {
            stop(name)
            core.state(name)
        }
        // The last file can have come after all.
        if (state is ModelState.Installed && !state.isOld) refresh(name)
        tellEngines()
    }

    private suspend fun refresh(name: String) {
        val status = try {
            when (val state = step { core.state(name) }) {
                is ModelState.Missing -> if (state.loaded > 0uL) Status.Cancelled(state.loaded, state.size) else Status.Missing(state.size)
                is ModelState.Installed -> Status.Installed(state.size, state.isOld)
            }
        } catch (error: ModelsException) {
            Status.Failed(error.text)
        }
        if (name !in loads) statuses[name] = status
    }

    private suspend fun tellEngines() = enginesChanged(step { core.engines() })

    private suspend fun <T> step(work: () -> T): T = withContext(line) { work() }
}

/** The bytes in a second, over the last few: the system tells of them only now and then. */
private class Speed {
    private val seen = ArrayDeque<Pair<Long, ULong>>()

    fun after(loaded: ULong): ULong {
        val now = System.nanoTime()
        seen += now to loaded
        while (seen.size > 6) seen.removeFirst()
        val (start, before) = seen.first()
        val seconds = (now - start) / 1e9
        return if (seconds < 1) 0uL else ((loaded - minOf(loaded, before)).toDouble() / seconds).toULong()
    }
}

/** What can be written for a model, in bytes; the system frees some for that. */
fun freeSpace(context: Context, folder: File): ULong {
    return try {
        val storage = context.getSystemService(StorageManager::class.java)
        storage.getAllocatableBytes(storage.getUuidForPath(folder)).toULong()
    } catch (_: IOException) {
        folder.usableSpace.toULong()
    }
}

fun modelTitle(name: String) = when (name) {
    "phonon" -> "Phonon, the voices"
    "aligner" -> "Alignment of recordings"
    else -> name
}

private val Exception.text: String
    get() = when (this) {
        is ModelsException.NoSpace -> "${(needed + 999_999uL) / 1_000_000uL} MB of free space are needed."
        is ModelsException.Damaged -> "A file arrived damaged. Try again."
        is ModelsException.InUse -> "Somebody listens to it. Stop the speech first."
        is ModelsException.Failed -> reason
        else -> message ?: toString()
    }
