package koro

import android.app.Application
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob

/** What lives as long as the process: the library with what plays, and an import that runs. */
class KoroApp : Application() {
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main)
    val library by lazy { LibraryModel(LibraryFolder(this), FileSound(this), StoredSettings(this), scope) }
    val importer by lazy { BookImporter(this, library, scope) }
}
