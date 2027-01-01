package koro

import android.app.Application
import android.system.Os
import java.io.File
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import uniffi.koro.KoroModels
import uniffi.koro.PlayerEvent

/** The core takes its number of threads from here, once. Four is the best on a phone with four fast cores. */
fun setThreads() = Os.setenv("RAYON_NUM_THREADS", "4", true)

/** What lives as long as the process: the library with what plays, and an import that runs. */
class KoroApp : Application() {
    override fun onCreate() {
        super.onCreate()
        setThreads()
    }

    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main)
    /** The models on this phone, for the player and for the settings. Whoever opens them is away from the main thread. They are beside
     * the downloads, so that a file is moved and not copied. */
    private val core by lazy { KoroModels(File(getExternalFilesDir(null) ?: filesDir, "Models").path) }
    val library by lazy { LibraryModel(LibraryFolder(this) { core }, SystemSound(this), StoredSettings(this), scope, awake = WakeLock(this, "playback"), stays = WakeLock(this, "work")) { freeSpace(this, filesDir) } }
    val models by lazy {
        val tell = { engines: List<String> ->
            library.player.send(PlayerEvent.EnginesChanged(engines))
            library.work.changed()
        }
        ModelsModel(SystemDownloads(this), { freeSpace(this, getExternalFilesDir(null) ?: filesDir) }, scope, enginesChanged = tell) { core }
    }
    /** What the lock screen shows and controls. */
    val sessionPlayer by lazy { SessionPlayer(this, library.player) }
    /** What keeps the app alive while it makes audio, and shows that. */
    val workNotice by lazy { WorkNotice(this) }
    val importer by lazy { BookImporter(this, library, scope) }
}
