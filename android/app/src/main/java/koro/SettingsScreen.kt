package koro

import android.text.format.Formatter
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Button
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.Icon
import androidx.compose.material3.LinearProgressIndicator
import androidx.compose.material3.ListItem
import androidx.compose.material3.ListItemDefaults
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Scaffold
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.TopAppBar
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.dp
import kotlin.math.abs
import uniffi.koro.Speech
import uniffi.koro.Voice

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun SettingsScreen(close: () -> Unit, appearance: Appearance, choose: (Appearance) -> Unit) {
    val player = LocalLibrary.current.player
    val models = LocalModels.current
    Scaffold(topBar = { TopAppBar(title = { Text("Settings") }, navigationIcon = { BackButton(close) }) }) { padding ->
        Column(Modifier.verticalScroll(rememberScrollState()).padding(padding)) {
            var expanded by remember { mutableStateOf(false) }
            Box {
                ListItem(headlineContent = { Text("Appearance") }, supportingContent = { Text(appearance.name) },
                    modifier = Modifier.clickable { expanded = true })
                DropdownMenu(expanded, { expanded = false }) {
                    for (mode in Appearance.entries) DropdownMenuItem(
                        text = { Text(mode.name) },
                        trailingIcon = if (mode == appearance) ({ Icon(painterResource(R.drawable.check), "Current") }) else null,
                        onClick = { expanded = false; choose(mode) },
                    )
                }
            }
            val facts = models?.facts ?: return@Column
            Heading("Voice")
            VoiceRows(player.voice, facts, choose = player::choose)
            Footer("Reads whatever has no audio and no voice of its own.")
            RecordingRows()
            Heading("Models")
            for (name in facts.names) ModelRow(name, models, Modifier.padding(horizontal = 16.dp, vertical = 8.dp), deletes = true)
            Footer("They work on this device, without a network. Audio that was made stays when they are deleted.")
        }
    }
    models?.problem?.let { problem ->
        AlertDialog(
            onDismissRequest = { models.problem = null },
            confirmButton = { TextButton({ models.problem = null }) { Text("OK") } },
            title = { Text("The model was not deleted") },
            text = { Text(problem) },
        )
    }
}

@Composable
fun Heading(text: String, modifier: Modifier = Modifier) = Text(
    text, modifier.padding(horizontal = 16.dp, vertical = 8.dp).semantics { heading() }, MaterialTheme.colorScheme.primary,
    style = MaterialTheme.typography.titleSmall,
)

@Composable
fun Footer(text: String) = Text(
    text, Modifier.padding(horizontal = 16.dp).padding(bottom = 16.dp), MaterialTheme.colorScheme.onSurfaceVariant,
    style = MaterialTheme.typography.bodySmall,
)

/** Chooses a voice and its speed. */
@Composable
fun VoiceRows(voice: Speech, facts: ModelsModel.Facts, isEnabled: Boolean = true, choose: (Speech) -> Unit) {
    var choosesVoice by remember { mutableStateOf(false) }
    var choosesSpeed by remember { mutableStateOf(false) }
    // One from another device or version is kept.
    val name = facts.voices.find { it.id == voice.voice }?.name ?: "${voice.voice} (not available)"
    val speeds = facts.speeds[voice.voice] ?: listOf(voice.speed)
    val speed = speeds.minByOrNull { abs(it - voice.speed) } ?: voice.speed
    val colors = if (isEnabled) ListItemDefaults.colors() else MaterialTheme.colorScheme.onSurface.copy(alpha = 0.38f).let {
        ListItemDefaults.colors(headlineColor = it, supportingColor = it)
    }
    ListItem(headlineContent = { Text("Voice") }, supportingContent = { Text(name) }, colors = colors, modifier = Modifier.clickable(isEnabled) { choosesVoice = true })
    Box {
        ListItem(
            headlineContent = { Text("Speed of speech") }, supportingContent = { Text(named(speed)) }, colors = colors,
            modifier = Modifier.clickable(isEnabled) { choosesSpeed = true },
        )
        DropdownMenu(choosesSpeed, { choosesSpeed = false }) {
            for (one in speeds) DropdownMenuItem(
                text = { Text(named(one)) },
                trailingIcon = if (one == speed) ({ Icon(painterResource(R.drawable.check), "Current") }) else null,
                onClick = {
                    choosesSpeed = false
                    choose(Speech(voice.voice, one))
                },
            )
        }
    }
    if (choosesVoice) AlertDialog(
        onDismissRequest = { choosesVoice = false },
        confirmButton = { TextButton({ choosesVoice = false }) { Text("Cancel") } },
        title = { Text("Voice") },
        text = {
            VoiceList(facts.voices, voice.voice) {
                choosesVoice = false
                choose(Speech(it, voice.speed))
            }
        },
    )
}

private val groups = listOf(
    Triple("American, women", "en-US", true), Triple("American, men", "en-US", false),
    Triple("British, women", "en-GB", true), Triple("British, men", "en-GB", false),
)

@Composable
private fun VoiceList(voices: List<Voice>, current: String, choose: (String) -> Unit) {
    // Headings and voices in one list, which opens at the one that is chosen.
    val rows = remember(voices) {
        groups.flatMap { (title, locale, isFemale) ->
            val group = voices.filter { it.locale == locale && it.isFemale == isFemale }
            if (group.isEmpty()) listOf() else listOf<Any>(title) + group
        }
    }
    val state = rememberLazyListState(maxOf(0, rows.indexOfFirst { it is Voice && it.id == current } - 1))
    LazyColumn(state = state) {
        items(rows) { row ->
            if (row is Voice) Row(
                Modifier.fillMaxWidth().clickable { choose(row.id) }.padding(horizontal = 16.dp, vertical = 12.dp),
                Arrangement.SpaceBetween, Alignment.CenterVertically,
            ) {
                Text(row.name, style = MaterialTheme.typography.bodyLarge)
                if (row.id == current) Icon(painterResource(R.drawable.check), "Current")
            } else Heading("$row")
        }
    }
}

/** What there is of a model, and what can be done about it. */
@Composable
fun ModelRow(name: String, models: ModelsModel, modifier: Modifier = Modifier, deletes: Boolean = false, forPlayback: Boolean = false) {
    var asks by remember { mutableStateOf(false) }
    val status = models.statuses[name]
    @Composable
    fun Action(label: String, act: () -> Unit) {
        if (forPlayback) Button(act, colors = koroButtonColors()) { Text(label) }
        else TextButton(act) { Text(label) }
    }
    Column(modifier.fillMaxWidth()) {
        Row(verticalAlignment = Alignment.CenterVertically) {
            Column(Modifier.weight(1f)) {
                if (forPlayback) Text("English voices", style = MaterialTheme.typography.titleMedium)
                else Text(modelTitle(name), style = MaterialTheme.typography.bodyLarge)
                detail(status)?.let {
                    val color = if (status is ModelsModel.Status.Failed) MaterialTheme.colorScheme.error else MaterialTheme.colorScheme.onSurfaceVariant
                    Text(it, color = color, style = MaterialTheme.typography.bodySmall)
                }
            }
            when (status) {
                is ModelsModel.Status.Missing -> Action("Download") { models.load(name) }
                is ModelsModel.Status.Cancelled -> Action("Continue") { models.load(name) }
                is ModelsModel.Status.Loading -> Action("Cancel") { models.cancel(name) }
                is ModelsModel.Status.Installed -> if (status.isOld) Action("Update") { models.load(name) }
                is ModelsModel.Status.Failed -> Action("Try again") { models.load(name) }
                ModelsModel.Status.Checking, null ->
                    CircularProgressIndicator(Modifier.padding(12.dp).size(20.dp).semantics { contentDescription = "Checking" }, color = koroAccent, strokeWidth = 2.dp)
            }
            val canBeDeleted = status is ModelsModel.Status.Cancelled || status is ModelsModel.Status.Installed || status is ModelsModel.Status.Failed
            if (deletes && canBeDeleted) TextButton({ asks = true }) { Text("Delete", color = MaterialTheme.colorScheme.error) }
        }
        if (status is ModelsModel.Status.Loading) LinearProgressIndicator(
            { (status.loaded.toDouble() / maxOf(status.size, 1uL).toDouble()).toFloat() },
            Modifier.fillMaxWidth().semantics { contentDescription = "Loaded" },
            color = koroAccent,
        )
    }
    if (asks) AlertDialog(
        onDismissRequest = { asks = false },
        confirmButton = { TextButton({ asks = false; models.delete(name) }) { Text("Delete", color = MaterialTheme.colorScheme.error) } },
        dismissButton = { TextButton({ asks = false }) { Text("Cancel") } },
        title = { Text("Delete this model?") },
        text = { Text("It can be downloaded again.") },
    )
}

@Composable
private fun detail(status: ModelsModel.Status?): String? {
    val context = LocalContext.current
    fun size(bytes: ULong) = Formatter.formatFileSize(context, bytes.toLong())
    return when (status) {
        is ModelsModel.Status.Missing -> size(status.size)
        is ModelsModel.Status.Cancelled -> "${size(status.loaded)} of ${size(status.size)} are here"
        is ModelsModel.Status.Loading -> when {
            status.waits -> "Waiting for the network"
            status.perSecond > 0uL -> "${size(status.loaded)} of ${size(status.size)}, ${size(status.perSecond)} a second"
            else -> "${size(status.loaded)} of ${size(status.size)}"
        }
        ModelsModel.Status.Checking -> "Checking"
        is ModelsModel.Status.Installed -> size(status.size) + if (status.isOld) ", a newer one is available" else ""
        is ModelsModel.Status.Failed -> status.reason
        null -> null
    }
}
