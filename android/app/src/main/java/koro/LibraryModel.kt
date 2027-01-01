package koro

import android.content.Context
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.compose.runtime.staticCompositionLocalOf
import java.io.File
import java.io.IOException
import java.util.concurrent.atomic.AtomicBoolean
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import uniffi.koro.AgreedAudio
import uniffi.koro.ChapterAudio
import uniffi.koro.Changes
import uniffi.koro.Folder
import uniffi.koro.KoroLibrary
import uniffi.koro.KoroLibraryInterface
import uniffi.koro.KoroModels
import uniffi.koro.KoroPlayer
import uniffi.koro.KoroPlayerInterface
import uniffi.koro.KoroWork
import uniffi.koro.KoroWorkInterface
import uniffi.koro.LibraryException
import uniffi.koro.LibraryObserver
import uniffi.koro.PlayerEvent
import uniffi.koro.RecordingFormat

class TextDocument(val fallback: String, val name: () -> String?, val copy: (File) -> Unit)

/** The library of the app, for the screens. */
val LocalLibrary = staticCompositionLocalOf<LibraryModel> { error("There is no library here") }

/** An open library, and what plays from it. */
class Core(val library: KoroLibraryInterface, val player: KoroPlayerInterface, val work: KoroWorkInterface? = null) {
    constructor(library: KoroLibrary, models: KoroModels) : this(library, KoroPlayer(library, models), KoroWork(library, models))
}

/** Makes a library ready in a folder. */
interface LibrarySource {
    fun open(): Core
    /** Deletes what is there first. */
    fun startOver(): Core
}

class LibraryFolder(private val context: Context, private val models: () -> KoroModels) : LibrarySource {
    private val path = File(context.filesDir, "library").path
    override fun open() = Core(KoroLibrary.open(path), models()).also { releaseUnusedRecordings(context) }
    override fun startOver() = Core(KoroLibrary.startOver(path), models()).also { releaseUnusedRecordings(context) }
}

/**
 * The library for the screens. There is one in the process: a folder is opened once. All the screens show are copies; after
 * a change they ask again. Every call to the core is made on `io`, and `scope` is of the main thread.
 */
class LibraryModel(
    private val source: LibrarySource,
    sound: SoundOutput,
    settings: PlayerSettings,
    private val scope: CoroutineScope,
    private val io: CoroutineDispatcher = Dispatchers.IO,
    awake: Awake? = null,
    /** While audio is made. */
    stays: Awake? = null,
    free: () -> ULong = { ULong.MAX_VALUE },
) {
    private val editors = mutableMapOf<String, EditorSave>()
    fun editor(key: String) = editors.getOrPut(key) { EditorSave(this, scope) }
    fun forgetEditor(key: String) { editors.remove(key) }

    private val core = CompletableDeferred<Core>()
    /** One change at a time, in the order they were asked for: of two places the later one stays. */
    private val changes = io.limitedParallelism(1)
    private var isOpening = false
    private var isRefreshing = false
    private var isStale = false
    /** How many lists of folders are on the screen, and whether only places have changed since the folders were read. A place is
     * saved all the time while a text is open, and then nobody sees a list. */
    private var lists = 0
    private var hasOldPlaces = false
    /** The notes of the player are about to be stored. */
    private val isStoring = AtomicBoolean()

    /** What plays. */
    val player = PlayerModel(sound, settings, scope, io, ::store, awake) { core.await().player }

    /** What the lock screen shows of it. */
    val nowPlaying = NowPlaying()

    /** What makes audio. */
    val work = WorkModel(free, scope, io, { problem = it }, stays) { core.await().work }

    init {
        player.told = { nowPlaying.show(it, folder(it.folder)) }
        player.speechEnded = work::wake
        player.wantsFile = ::alignToListen
    }

    private fun folder(id: String?) = folders?.find { it.id == id }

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
        if (isOpening || core.isCompleted) return
        isOpening = true
        failure = null
        scope.launch {
            try {
                val opened = withContext(io) { if (startOver) source.startOver() else source.open() }
                opened.library.setObserver(object : LibraryObserver {
                    // On the thread of the call that made the change.
                    override fun changed(changes: Changes) {
                        scope.launch { noteChanges(changes) }
                    }
                })
                core.complete(opened)
                // Jobs of an earlier run.
                work.wake()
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
        if (changes.jobs.isNotEmpty()) work.changed()
        // Another voice of a book, or audio from elsewhere, can end what waits.
        else if (changes.folders.isNotEmpty() || changes.entries.isNotEmpty()) work.wake()
        player.send(PlayerEvent.LibraryChanged(changes))
        if (changes.folderPlaces.isNotEmpty()) hasOldPlaces = true
        if (changes.folders.isNotEmpty() || hasOldPlaces && lists > 0) refresh()
    }

    /** A list of folders came on the screen, or left it. */
    fun showsList(isShown: Boolean) {
        lists += if (isShown) 1 else -1
        if (isShown && hasOldPlaces) scope.launch { refresh() }
    }

    /** Reads the folders again. Changes that come meanwhile are read together, once more, so that the last answer is the newest. */
    private suspend fun refresh() {
        isStale = true
        if (isRefreshing) return
        isRefreshing = true
        try {
            while (isStale) {
                isStale = false
                hasOldPlaces = false
                attempt {
                    folders = ask { it.folders() }
                    nowPlaying.foldersChanged(::folder)
                }
            }
        } finally {
            isRefreshing = false
        }
    }

    /** Asks the core for something to show. It waits until the library is open. */
    suspend fun <T> ask(work: (KoroLibraryInterface) -> T): T = call(io, work)

    /** As `ask`, after every change that was asked for before. */
    suspend fun <T> askInOrder(work: (KoroLibraryInterface) -> T): T = call(changes, work)

    /** As `askInOrder`, also after what the user did in the player and in other texts: for a text that is opened. */
    suspend fun <T> askInOrderWithPlayer(work: (KoroLibraryInterface) -> T): T {
        player.tellPlaces()
        player.settle()
        return askInOrder(work)
    }

    private suspend fun <T> call(dispatcher: CoroutineDispatcher, work: (KoroLibraryInterface) -> T): T {
        val library = core.await().library
        return withContext(dispatcher) { work(library) }
    }

    /** Stores where the user is, with the changes. The core says once why it fails, and keeps the places. */
    private fun store() {
        if (isStoring.getAndSet(true)) return
        scope.launch(start = CoroutineStart.UNDISPATCHED) {
            attempt {
                val player = core.await().player
                withContext(changes) {
                    // Before it: what is noted from now on may come too late for this one.
                    isStoring.set(false)
                    player.store()
                }
            }
        }
    }

    /** The app leaves the screen, and can be stopped any time: stores all that the user did. */
    fun leave() = scope.launch {
        player.tellPlaces()
        player.send(PlayerEvent.WentToBackground)
        player.settle()
        store()
        askInOrder { }
    }

    /** A provider can wait on the network. Only the core call belongs in the queue of changes. */
    fun importTexts(folder: String, directory: File, documents: List<TextDocument>) = scope.launch {
        val failures = mutableListOf<String>()
        for (document in documents) {
            var name = document.fallback
            val imported = attempt {
                withContext(io) {
                    name = document.name() ?: name
                    val file = File.createTempFile("text", ".tmp", directory)
                    try {
                        document.copy(file)
                        askInOrder { it.addTextFile(folder, file.path, name) }
                    } finally {
                        file.delete()
                    }
                }
            }
            if (!imported) {
                failures += "$name: ${problem.orEmpty()}"
                problem = failures.joinToString("\n")
            }
        }
    }

    /** Makes a change. It outlives the screen that asked for it, and shows why it failed. */
    fun change(failed: () -> Unit = {}, work: (KoroLibraryInterface) -> Unit) {
        // It waits in line before this returns, so that the order is that of the calls.
        scope.launch(start = CoroutineStart.UNDISPATCHED) { if (!attempt { askInOrder(work) }) failed() }
    }

    /** As `change`, for the jobs that make audio: after the voice the user chose before, and one after the other. */
    fun changeJobs(change: (KoroWorkInterface) -> Unit) {
        scope.launch(start = CoroutineStart.UNDISPATCHED) { attempt { work.call(changes, change) } }
    }

    /** The one that plays keeps its audio. */
    fun canRemoveAudio(audio: ChapterAudio) = audio.canRemoveAudio && audio.entry.id != playing

    /** What the user was asked about. The entry that plays by now keeps its own. */
    fun removeAudio(agreed: List<AgreedAudio>) {
        val playing = playing
        changeJobs { it.removeAudio(agreed, playing) }
    }

    private val playing get() = player.held.run { entry.takeIf { isWanted } }

    /** What is still copied takes the place of the file there is now, so it is waited for. */
    /** All that the notification stands for, and nothing that came since. What failed stays, and so do chosen files. */
    fun cancelWork() {
        val entries = work.toDo.jobs.map { it.entry }
        changeJobs { it.cancel(entries) }
    }

    private fun alignToListen(entry: String) { if (entry !in work.copying) changeJobs { it.alignToListen(entry) } }

    /** The entry gets a recording, which outlives the screen as a change does. With `agreed` it is aligned then, and those are the recordings the
     * user agreed to lose. `fetch` puts it into the file it is given and says its name. */
    fun chooseRecording(
        entry: String, format: RecordingFormat, agreed: List<String>?, copy: File,
        fromDraft: Boolean = false, fetch: (File) -> String?,
    ) {
        if (entry in work.copying) return
        scope.launch {
            val isChosen = attempt { work.chooseFile(entry, format, copy, fetch) }
            if (!isChosen && fromDraft) {
                problem = "The entry was saved without its recording. " + (problem ?: "Copy cancelled.")
            }
            // The user can have pressed Play before or meanwhile.
            if (player.held.awaitedFile == entry) alignToListen(entry)
            if (isChosen && agreed != null) changeJobs { it.align(listOf(entry), agreed) }
        }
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
            problem = if (error is LibraryException.NoSpace) "Not enough space: ${(error.needed + 999_999uL) / 1_000_000uL} MB are needed" else error.toString()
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
