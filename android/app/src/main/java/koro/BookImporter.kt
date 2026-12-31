package koro

import android.content.Context
import android.net.Uri
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.compose.runtime.staticCompositionLocalOf
import java.io.File
import java.util.UUID
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import uniffi.koro.ImportListener
import uniffi.koro.ImportRequest
import uniffi.koro.ImportStep

val LocalImporter = staticCompositionLocalOf<BookImporter> { error("There is no importer here") }

/** Imports books, one at a time. */
class BookImporter(private val context: Context, private val library: LibraryModel, private val scope: CoroutineScope) {
    class Progress(val step: String, val share: Float)

    /** That of the import that runs. */
    var progress by mutableStateOf<Progress?>(null)
        private set

    fun importBook(uri: Uri, parent: String?) {
        if (progress != null) return
        progress = Progress("Copying", 0f)
        scope.launch {
            // The core reads files, and a document of another app is none.
            val copy = File(context.cacheDir, "${UUID.randomUUID()}.epub")
            try {
                library.attempt {
                    val name = withContext(Dispatchers.IO) { fetchDocument(context, uri, copy) }
                    // It keeps the voice the app has now.
                    val request = ImportRequest(copy.path, name, parent, library.player.voice)
                    val started = System.nanoTime()
                    val outcome = library.ask { it.importBook(request, Listener()) }
                    log("imported ${outcome.title}, ${outcome.chapterCount} chapters", started)
                }
            } finally {
                copy.delete()
                progress = null
            }
        }
    }

    private inner class Listener : ImportListener {
        override fun progress(step: ImportStep, share: Double): Boolean {
            val text = when (step) {
                ImportStep.COPYING -> "Copying"
                ImportStep.READING -> "Reading the book"
                ImportStep.SAVING_IMAGES -> "Saving images"
                ImportStep.SAVING -> "Saving"
            }
            scope.launch { if (progress != null) progress = Progress(text, share.toFloat()) }
            return true
        }

        override fun cover(image: String): ByteArray? = makeBookCover(image)
    }
}
