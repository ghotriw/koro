package koro

import android.Manifest.permission.POST_NOTIFICATIONS
import android.content.Intent
import android.content.pm.PackageManager
import android.os.Bundle
import androidx.activity.ComponentActivity
import androidx.activity.compose.BackHandler
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import androidx.activity.result.contract.ActivityResultContracts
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
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.SideEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.saveable.rememberSaveableStateHolder
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.unit.dp
import androidx.core.view.WindowCompat
import uniffi.koro.LibraryException
import uniffi.koro.PlayerEvent

class MainActivity : ComponentActivity() {
    override fun onCreate(state: Bundle?) {
        super.onCreate(state)
        enableEdgeToEdge()
        val app = application as KoroApp
        app.library.nowPlaying.surface = app.sessionPlayer
        app.library.work.surface = app.workNotice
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
        val library = (application as KoroApp).library
        library.player.send(PlayerEvent.CameToFront)
        library.work.goOn()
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
        Button({ library.open() }, colors = koroButtonColors()) { Text("Try again") }
        if (failure is LibraryException.OtherFormat) TextButton({ asksToDelete = true }) { Text("Start over…") }
    }
    if (asksToDelete) AlertDialog(
        onDismissRequest = { asksToDelete = false },
        confirmButton = { TextButton({ library.open(startOver = true) }) { Text("Delete everything", color = MaterialTheme.colorScheme.error) } },
        dismissButton = { TextButton({ asksToDelete = false }) { Text("Cancel") } },
        title = { Text("Delete the library and start over?") },
        text = { Text("All books, entries, notes and audio of the library on this device will be deleted.") },
    )
}

/** Asks when there is something to show for the first time. Without a yes audio is made all the same, and the system asks no more after the second no. */
@Composable
private fun ComponentActivity.AskForNotifications() {
    val ask = rememberLauncherForActivityResult(ActivityResultContracts.RequestPermission()) {}
    val isBusy = LocalLibrary.current.work.isBusy
    LaunchedEffect(isBusy) {
        if (isBusy && checkSelfPermission(POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED) ask.launch(POST_NOTIFICATIONS)
    }
}

/** What is on the screen: the last of the places the user went to. */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
private fun ComponentActivity.Koro() {
    val library = LocalLibrary.current
    val prefs = remember { getSharedPreferences("appearance", 0) }
    var appearance by remember {
        mutableStateOf(Appearance.entries.find { it.name == prefs.getString("mode", null) } ?: Appearance.System)
    }
    KoroTheme(appearance) {
        val dark = LocalDark.current
        SideEffect {
            val bars = WindowCompat.getInsetsController(window, window.decorView)
            bars.isAppearanceLightStatusBars = !dark
            bars.isAppearanceLightNavigationBars = !dark
        }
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
            AskForNotifications()
            val playback = if (path.lastOrNull() is Opening) readers.getOrPut(path.size, library.player::reader) else null
            val hasMiniPlayer = library.player.held.hasMiniPlayer(playback?.status?.entry)
            Column {
                Box(Modifier.weight(1f).then(if (hasMiniPlayer) Modifier.consumeWindowInsets(WindowInsets.navigationBars) else Modifier)) {
                    screens.SaveableStateProvider(path.size) {
                        when (val route = path.lastOrNull()) {
                            null -> LibraryScreen(null, ::open, ::close)
                            SettingsRoute -> SettingsScreen(::close, appearance) {
                                appearance = it
                                prefs.edit().putString("mode", it.name).apply()
                            }
                            is AudioRoute -> BookAudioScreen(route.book, ::close)
                            is Opening -> ReaderScreen(route, playback!!, ::open, ::close)
                            is FolderRoute -> if (route.isBook) {
                                BookScreen(route.id, ::open, { open(AudioRoute(route.id)) }, ::close)
                            } else LibraryScreen(route.id, ::open, ::close)
                        }
                    }
                }
                if (hasMiniPlayer) {
                    PlayerBanner(library.player.held)
                    MiniPlayer(::open)
                }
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
