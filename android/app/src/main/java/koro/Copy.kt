package koro

import android.content.ClipData
import android.os.RemoteException
import androidx.compose.runtime.Composable
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.ui.platform.ClipEntry
import androidx.compose.ui.platform.LocalClipboard
import kotlinx.coroutines.launch

/** Copies a text, or says that Android does not take so much of it: about a megabyte. */
@Composable
fun rememberCopy(): (String) -> Unit {
    val copy = rememberCopyThen()
    return { copy(it) {} }
}

/** Only give up the editor's text once Android has accepted it. */
@Composable
fun rememberCopyThen(): (String, () -> Unit) -> Unit {
    val library = LocalLibrary.current
    val clipboard = LocalClipboard.current
    val scope = rememberCoroutineScope()
    return { text, done ->
        scope.launch {
            try {
                clipboard.setClipEntry(ClipEntry(ClipData.newPlainText("", text)))
                done()
            } catch (error: RuntimeException) {
                if (error.cause !is RemoteException) throw error
                library.problem = "This is too much text to copy at once."
            }
        }
    }
}
