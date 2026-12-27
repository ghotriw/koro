package koro

import android.content.Intent
import android.os.Bundle
import androidx.activity.ComponentActivity
import androidx.activity.compose.BackHandler
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import androidx.compose.foundation.isSystemInDarkTheme
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.padding
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Button
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.dynamicDarkColorScheme
import androidx.compose.material3.dynamicLightColorScheme
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.unit.dp
import uniffi.koro.LibraryException

class MainActivity : ComponentActivity() {
    override fun onCreate(state: Bundle?) {
        super.onCreate(state)
        enableEdgeToEdge()
        LibraryModel.open(applicationContext)
        if (state == null) importFrom(intent)
        setContent { Koro() }
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        importFrom(intent)
    }

    private fun importFrom(intent: Intent) {
        if (intent.action == Intent.ACTION_VIEW) intent.data?.let { LibraryModel.importBook(it, null) }
    }
}

/** The library could not be opened. It is replaced only when it has another format and the user agrees. */
@Composable
private fun NotOpened(failure: LibraryException) {
    val context = LocalContext.current.applicationContext
    var asks by remember { mutableStateOf(false) }
    Column(Modifier.fillMaxSize().padding(32.dp), Arrangement.Center, Alignment.CenterHorizontally) {
        Text("The library cannot be opened", style = MaterialTheme.typography.titleLarge)
        Text(failure.toString(), Modifier.padding(vertical = 16.dp))
        Button({ LibraryModel.open(context) }) { Text("Try again") }
        if (failure is LibraryException.OtherFormat) TextButton({ asks = true }) { Text("Start over…") }
    }
    if (asks) AlertDialog(
        onDismissRequest = { asks = false },
        confirmButton = { TextButton({ LibraryModel.open(context, startOver = true) }) { Text("Delete and start over") } },
        dismissButton = { TextButton({ asks = false }) { Text("Cancel") } },
        text = { Text("All books, entries, notes and audio of the library on this phone will be deleted.") },
    )
}

/** What is on the screen: the folders passed on the way, and the text that is read. */
@Composable
private fun Koro() {
    val context = LocalContext.current
    val colors = if (isSystemInDarkTheme()) dynamicDarkColorScheme(context) else dynamicLightColorScheme(context)
    MaterialTheme(colors) {
        Surface {
            LibraryModel.failure?.let {
                NotOpened(it)
                return@Surface
            }
            var path by rememberSaveable { mutableStateOf(listOf<String>()) }
            var reading by rememberSaveable { mutableStateOf<String?>(null) }
            BackHandler(reading != null || path.isNotEmpty()) {
                if (reading != null) reading = null else path = path.dropLast(1)
            }
            reading.let { id ->
                if (id != null) {
                    ReaderScreen(id, close = { reading = null })
                } else {
                    LibraryScreen(path.lastOrNull(), enter = { path = path + it }, read = { reading = it })
                }
            }
            LibraryModel.problem?.let { problem ->
                AlertDialog(
                    onDismissRequest = { LibraryModel.problem = null },
                    confirmButton = { TextButton({ LibraryModel.problem = null }) { Text("OK") } },
                    text = { Text(problem) },
                )
            }
        }
    }
}
