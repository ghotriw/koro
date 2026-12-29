package koro

import android.content.Intent
import android.os.Bundle
import androidx.activity.ComponentActivity
import androidx.activity.compose.BackHandler
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import androidx.compose.foundation.isSystemInDarkTheme
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.consumeWindowInsets
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.navigationBars
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Button
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Scaffold
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.TopAppBar
import androidx.compose.material3.dynamicDarkColorScheme
import androidx.compose.material3.dynamicLightColorScheme
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.derivedStateOf
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.saveable.rememberSaveableStateHolder
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalView
import androidx.compose.ui.unit.dp
import uniffi.koro.FolderKind
import uniffi.koro.LibraryException
import uniffi.koro.PlayerEvent

class MainActivity : ComponentActivity() {
    override fun onCreate(state: Bundle?) {
        super.onCreate(state)
        enableEdgeToEdge()
        val app = application as KoroApp
        app.library.nowPlaying.surface = app.sessionPlayer
        app.library.open()
        if (state == null) importFrom(intent)
        setContent {
            CompositionLocalProvider(
                LocalLibrary provides app.library, LocalImporter provides app.importer, LocalModels provides app.models,
            ) { Koro() }
        }
    }

    override fun onStart() {
        super.onStart()
        (application as KoroApp).library.player.send(PlayerEvent.CameToFront)
    }

    /** From here on the system can end the process any time. */
    override fun onStop() {
        super.onStop()
        (application as KoroApp).library.leave()
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        importFrom(intent)
    }

    private fun importFrom(intent: Intent) {
        if (intent.action == Intent.ACTION_VIEW) intent.data?.let { (application as KoroApp).importer.importBook(it, null) }
    }
}

/** The library could not be opened. It is replaced only when it has another format and the user agrees. */
@Composable
internal fun NotOpened(failure: LibraryException) {
    val library = LocalLibrary.current
    var asksToDelete by remember { mutableStateOf(false) }
    // The reason can be long and the screen small.
    val modifier = Modifier.fillMaxSize().verticalScroll(rememberScrollState()).padding(32.dp)
    Column(modifier, Arrangement.Center, Alignment.CenterHorizontally) {
        Text("The library cannot be opened", style = MaterialTheme.typography.titleLarge)
        Text(failure.toString(), Modifier.padding(vertical = 16.dp))
        Button({ library.open() }) { Text("Try again") }
        if (failure is LibraryException.OtherFormat) TextButton({ asksToDelete = true }) { Text("Start over…") }
    }
    if (asksToDelete) AlertDialog(
        onDismissRequest = { asksToDelete = false },
        confirmButton = { TextButton({ library.open(startOver = true) }) { Text("Delete and start over") } },
        dismissButton = { TextButton({ asksToDelete = false }) { Text("Cancel") } },
        text = { Text("All books, entries, notes and audio of the library on this phone will be deleted.") },
    )
}

/** What is on the screen: the last of the places the user went to. */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
private fun Koro() {
    val library = LocalLibrary.current
    val context = LocalContext.current
    val colors = if (isSystemInDarkTheme()) dynamicDarkColorScheme(context) else dynamicLightColorScheme(context)
    MaterialTheme(colors) {
        Surface {
            library.failure?.let {
                NotOpened(it)
                return@Surface
            }
            var path by rememberSaveable { mutableStateOf(listOf<Route>()) }
            // What a screen under others keeps, such as how far it is scrolled.
            val screens = rememberSaveableStateHolder()
            // The player of each text in the path, by its place there. A text under others stays open for the core.
            val readers = remember { HashMap<Int, ReaderPlayback>() }
            DisposableEffect(library) { onDispose { readers.values.forEach(library.player::close) } }
            fun open(route: Route) { path = path + route }
            fun close() {
                readers.remove(path.size)?.let(library.player::close)
                screens.removeState(path.size)
                path = path.dropLast(1)
            }
            BackHandler(path.isNotEmpty(), ::close)
            // The phone does not fall asleep over the work, while Koro is on the screen.
            val isWorking by remember { derivedStateOf { library.work.progress != null } }
            LocalView.current.keepScreenOn = isWorking
            val playback = if (path.lastOrNull() is Opening) readers.getOrPut(path.size, library.player::reader) else null
            val hasMiniPlayer = library.player.held.hasMiniPlayer(playback?.status?.entry)
            Column {
                Box(Modifier.weight(1f).then(if (hasMiniPlayer) Modifier.consumeWindowInsets(WindowInsets.navigationBars) else Modifier)) {
                    screens.SaveableStateProvider(path.size) {
                        when (val route = path.lastOrNull()) {
                            null -> LibraryScreen(null, ::open, ::close)
                            SettingsRoute -> SettingsScreen(::close)
                            is AudioRoute -> BookAudioScreen(route.book, ::close)
                            is Opening -> ReaderScreen(route, playback!!, ::open, ::close)
                            is FolderRoute -> {
                                val folders = library.folders
                                val folder = folders?.find { it.id == route.id }
                                when (folder?.kind) {
                                    FolderKind.BOOK -> BookScreen(route.id, ::open, { open(AudioRoute(route.id)) }, ::close)
                                    FolderKind.COLLECTION -> LibraryScreen(route.id, ::open, ::close)
                                    // Not read yet, or gone, such as one of a library that was started over.
                                    null -> {
                                        Scaffold(topBar = { TopAppBar(title = {}, navigationIcon = { BackButton(::close) }) }) { Box(Modifier.padding(it)) }
                                        LaunchedEffect(folders != null) { if (folders != null) close() }
                                    }
                                }
                            }
                        }
                    }
                }
                if (hasMiniPlayer) MiniPlayer(::open)
            }
            library.problem?.let { problem ->
                AlertDialog(
                    onDismissRequest = { library.problem = null },
                    confirmButton = { TextButton({ library.problem = null }) { Text("OK") } },
                    text = { Text(problem) },
                )
            }
        }
    }
}
