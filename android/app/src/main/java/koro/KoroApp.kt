package koro

import android.app.Application
import android.system.Os
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob

/** The core takes its number of threads from here, once. Four is the best on a phone with four fast cores. */
fun setThreads() = Os.setenv("RAYON_NUM_THREADS", "4", true)

/** What lives as long as the process: the library with what plays, and an import that runs. */
class KoroApp : Application() {
    override fun onCreate() {
        super.onCreate()
        setThreads()
    }

    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main)
    val library by lazy { LibraryModel(LibraryFolder(this), SystemSound(this), StoredSettings(this), scope, awake = WakeLock(this)) }
    /** What the lock screen shows and controls. */
    val sessionPlayer by lazy { SessionPlayer(this, library.player) }
    val importer by lazy { BookImporter(this, library, scope) }
}
