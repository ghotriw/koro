package koro

import android.content.Context
import android.text.format.Formatter
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Checkbox
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.LinearProgressIndicator
import androidx.compose.material3.ListItem
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.ModalBottomSheet
import androidx.compose.material3.Scaffold
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.TopAppBar
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.dp
import uniffi.koro.AgreedAudio
import uniffi.koro.AudioOrigin
import uniffi.koro.AudioState
import uniffi.koro.BookAudio
import uniffi.koro.ChapterAudio
import uniffi.koro.ChosenFile
import uniffi.koro.Entry
import uniffi.koro.EntryAudio
import uniffi.koro.JobFailure
import uniffi.koro.JobState
import uniffi.koro.Speech

/** The audio of a book: its voice, and for each chapter what there is and what is being made. Nothing is made until the user asks. */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun BookAudioScreen(id: String, close: () -> Unit) {
    val library = LocalLibrary.current
    val facts = LocalModels.current?.facts
    val voice = library.player.voice
    var page by remember(id) { mutableStateOf<BookAudio?>(null) }
    var selection by remember(id) { mutableStateOf(setOf<String>()) }
    /** What waits for a yes, since it replaces audio. */
    var replacing by remember { mutableStateOf<List<ChapterAudio>?>(null) }
    /** Recordings that would be replaced, and what is done once the user agrees to that. */
    var losing by remember { mutableStateOf<Losing?>(null) }
    /** Audio that the user is asked about before it is removed. */
    var removing by remember { mutableStateOf<List<ChapterAudio>?>(null) }
    val pick = rememberRecordingPicker()
    val speech = library.folders?.find { it.id == id }?.speech
    LaunchedEffect(id, library.entryRevision, library.work.revision, speech, voice) {
        library.attempt { page = library.work.ask { it.bookAudio(id, voice) } }
    }

    fun generate(chapters: List<ChapterAudio>) {
        selection = emptySet()
        library.changeJobs { it.generate(chapters.map { chapter -> chapter.entry.id }, voice) }
    }

    /** Asks first when some of them have audio. The core gets all that were asked for and passes over what needs nothing: one chapter goes before
     * whole books, and the rest of a book is no single chapter. */
    fun ask(chapters: List<ChapterAudio>) {
        if (chapters.any { it.isNeeded && it.isOutdated }) replacing = chapters else generate(chapters)
    }

    /** `agreed` is the recording that the user was asked about. */
    fun again(entry: Entry, agreed: String?) = library.changeJobs { it.generateAgain(entry.id, voice, agreed) }

    /** Asks first when some of them have a recording already. */
    fun align(chapters: List<ChapterAudio>) {
        val agreed = chapters.map { it.entry }.filter { it.hasRecording }.mapNotNull { it.audioHash }
        val start = { library.changeJobs { it.align(chapters.map { chapter -> chapter.entry.id }, agreed) } }
        if (agreed.isEmpty()) start() else losing = Losing(agreed.size, start)
    }

    Scaffold(
        topBar = {
            TopAppBar(
                title = { Text("Audio") }, navigationIcon = { BackButton(close) },
                actions = {
                    page?.let { page ->
                        val chosen = page.chapters.filter { it.entry.id in selection }
                        val jobs = page.chapters.filter { it.job != null }.map { it.entry.id }
                        Menu("Generate", R.drawable.more) { act ->
                            Item("Generate selected (${chosen.size})", chosen.any { it.isNeeded }) { act { ask(chosen) } }
                            Item("Generate all", page.chapters.any { it.isNeeded }) { act { ask(page.chapters) } }
                            // One that failed is tried again by itself.
                            val files = page.chapters.filter { it.chosen != null && it.job == null }
                            // A file that is still copied would be left out, or the one before it aligned.
                            val isCopying = page.chapters.any { it.entry.id in library.work.copying }
                            Item("Align the chosen files", files.isNotEmpty() && !isCopying) { act { align(files) } }
                            Item("Select all") { act { selection = page.chapters.map { it.entry.id }.toSet() } }
                            Item("Clear selection", selection.isNotEmpty()) { act { selection = emptySet() } }
                            Item("Cancel all", jobs.isNotEmpty()) { act { library.changeJobs { it.cancel(jobs) } } }
                            val generated = chosen.filter { !it.entry.hasRecording }
                            val removed = generated.count { library.canRemoveAudio(it) }
                            Item("Remove selected audio ($removed)…", removed > 0) { act { removing = generated } }
                        }
                    }
                },
            )
        },
    ) { padding ->
        val shown = page ?: return@Scaffold
        LazyColumn(contentPadding = padding) {
            item { VoiceOfBook(shown) { speech -> library.change { it.setSpeech(id, speech) } } }
            item { Heading("Chapters") }
            items(shown.chapters, key = { it.entry.id }) { chapter ->
                val entry = chapter.entry
                val percent = library.work.progress?.takeIf { it.entry == entry.id }?.percent
                ListItem(
                    headlineContent = { Text(entry.title.ifEmpty { "Untitled" }) },
                    supportingContent = {
                        Column {
                            Text(entry.audioText(chapter.isOutdated, facts))
                            chapter.chosen?.let { Text("File: ${it.text}") }
                            if (entry.id in library.work.copying) Text("Copying the file…")
                            chapter.job?.let { JobLine(it, percent, chapter.chosen != null) }
                        }
                    },
                    leadingContent = {
                        Checkbox(
                            entry.id in selection, { selection = if (it) selection + entry.id else selection - entry.id },
                            Modifier.semantics { contentDescription = "Select ${entry.title}" },
                            colors = koroCheckboxColors(),
                        )
                    },
                    trailingContent = {
                        Menu("More", R.drawable.more) { act ->
                            val job = chapter.job
                            if (job is JobState.Failed) Item("Try again") { act { library.changeJobs { it.retry(entry.id) } } }
                            when {
                                job != null -> Item("Cancel") { act { library.changeJobs { it.cancel(listOf(entry.id)) } } }
                                chapter.chosen != null -> Item("Align", entry.id !in library.work.copying) { act { align(listOf(chapter)) } }
                                entry.audioHash == null -> Item("Generate", chapter.isNeeded) { act { ask(listOf(chapter)) } }
                                else -> Item("Generate again") {
                                    act { if (entry.hasRecording) losing = Losing(1) { again(entry, entry.audioHash) } else again(entry, null) }
                                }
                            }
                            Item("Generate from here to the end") {
                                act { ask(shown.chapters.dropWhile { it.entry.id != entry.id }) }
                            }
                            Item("Choose file…", entry.textLength > 0u && entry.id !in library.work.copying) { act { pick(entry, false) } }
                            if (chapter.chosen != null) Item(entry.forgetTitle(isInBook = true), entry.id !in library.work.copying) { act { library.changeJobs { it.forgetFile(entry.id) } } }
                            // Disabled while it plays.
                            if (chapter.canRemoveAudio) Item(entry.removeTitle, library.canRemoveAudio(chapter)) { act { removing = listOf(chapter) } }
                        }
                    },
                )
            }
            // Those that can have audio: a cover has no text.
            val all = shown.chapters.filter { it.entry.textLength > 0u || it.entry.audioHash != null }
            val ready = all.count { it.entry.audio is AudioState.Here && !it.isOutdated }
            item { Footer("$ready of ${all.size} chapters are ready") }
        }
    }
    replacing?.let { chapters ->
        AlertDialog(
            onDismissRequest = { replacing = null },
            confirmButton = { TextButton({ replacing = null; generate(chapters) }) { Text("Generate ${chapters.count { it.isNeeded }} chapters") } },
            dismissButton = { TextButton({ replacing = null }) { Text("Cancel") } },
            title = { Text("Replace the audio?") },
            text = {
                val replaced = chapters.count { it.isNeeded && it.isOutdated }
                Text("$replaced of these chapters have audio with another voice, speed or model. It plays until the new one is ready.")
            },
        )
    }
    losing?.let { AskToLoseRecordings(it.count, { losing = null }, it.replace) }
    removing?.let { AskToRemoveAudio(it, { removing = null }) { selection = emptySet() } }
}

private class Losing(val count: Int, val replace: () -> Unit)

/** Recordings are only removed one by one. */
@Composable
private fun AskToRemoveAudio(chapters: List<ChapterAudio>, close: () -> Unit, done: () -> Unit = {}) {
    val library = LocalLibrary.current
    // As it was when the user was asked: playback can go on to another chapter while the question is there.
    val removed = remember(chapters) { chapters.filter { library.canRemoveAudio(it) }.map { it.entry } }
    val agreed = removed.mapNotNull { entry -> entry.audioHash?.let { AgreedAudio(entry.id, it, entry.hasRecording) } }
    val isRecording = chapters.any { it.entry.hasRecording }
    AlertDialog(
        onDismissRequest = close,
        confirmButton = {
            TextButton({ close(); library.removeAudio(agreed); done() }, enabled = removed.isNotEmpty()) {
                Text(if (isRecording) "Delete recording" else "Remove audio", color = MaterialTheme.colorScheme.error)
            }
        },
        dismissButton = { TextButton(close) { Text("Cancel") } },
        title = { Text(if (isRecording) "Delete your recording?" else if (removed.size <= 1) "Remove the audio?" else "Remove the audio of ${removed.size} chapters?") },
        text = {
            val playing = if (removed.size < chapters.count { it.canRemoveAudio }) " The chapter that is playing keeps its audio." else ""
            Text(if (isRecording) "Koro cannot bring it back." else "You can generate it again.$playing")
        },
    )
}

private val Entry.removeTitle get() = if (hasRecording) "Delete recording…" else "Remove audio…"

@Composable
private fun VoiceOfBook(page: BookAudio, choose: (Speech) -> Unit) {
    val models = LocalModels.current
    val facts = models?.facts ?: return
    Column {
        Heading("Voice")
        VoiceRows(page.speech, facts, choose = choose)
        Footer(
            if (page.chapters.any { it.isOutdated }) "Some chapters have audio with another voice, speed or model. It plays until you generate it again."
            else "Another voice or speed makes the generated audio outdated. Nothing is made until you ask.",
        )
        MissingModels(page.chapters.map { it.job }, models)
    }
}

/** The models that jobs wait for, with their downloads. */
@Composable
fun MissingModels(jobs: List<JobState?>, models: ModelsModel) {
    for (name in models.facts?.names.orEmpty()) {
        if (JobState.NoModel(name) in jobs) ModelRow(name, models, Modifier.padding(horizontal = 16.dp, vertical = 8.dp))
    }
}

/** How far a job is. `percent` is that of what is made at this moment. */
@Composable
fun JobLine(job: JobState, percent: Int?, isAlignment: Boolean = false) {
    if (percent != null && job !is JobState.Failed) {
        Text(if (isAlignment) "Aligning, $percent%" else "Generating, $percent%")
        LinearProgressIndicator({ percent / 100f }, Modifier.fillMaxWidth().padding(vertical = 4.dp), color = koroAccent)
    } else {
        Text(job.text(LocalContext.current), color = if (job is JobState.Failed) MaterialTheme.colorScheme.error else MaterialTheme.colorScheme.onSurfaceVariant)
    }
}

/** The audio of one entry that is no part of a whole book, or a chapter outside the flow of its book. */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun EntryAudioSheet(id: String, close: () -> Unit) {
    val library = LocalLibrary.current
    val models = LocalModels.current
    val app = library.player.voice
    var shown by remember { mutableStateOf<EntryAudio?>(null) }
    var chosen by remember { mutableStateOf<Speech?>(null) }
    var losing by remember { mutableStateOf<Losing?>(null) }
    var removing by remember { mutableStateOf<ChapterAudio?>(null) }
    val pick = rememberRecordingPicker()
    LaunchedEffect(id, library.entryRevision, library.work.revision, app) {
        library.attempt { shown = library.work.ask { it.entryAudio(id, app) } }
    }
    ModalBottomSheet(close) {
        // On its side a phone is lower than this.
        Column(Modifier.verticalScroll(rememberScrollState()).padding(bottom = 24.dp)) {
            val (audio, speech, isInBook) = shown ?: return@Column
            val (entry, job) = audio.entry to audio.job
            val facts = models?.facts
            // A job keeps the voice it was asked for with.
            val voice = if (job != null) speech else chosen ?: speech
            fun generate(agreed: String?) = library.changeJobs { it.generateAgain(id, voice, agreed) }
            if (!isInBook && facts != null && audio.chosen == null) {
                Heading("Voice")
                VoiceRows(voice, facts, isEnabled = job == null) { chosen = it }
                Footer("For the audio of this text alone.")
            }
            if (models != null) MissingModels(listOf(job), models)
            ListItem(
                headlineContent = { Text("Audio") },
                supportingContent = {
                    Column {
                        Text(entry.audioText(audio.isOutdated, facts))
                        audio.chosen?.let { Text("File: ${it.text}") }
                        if (id in library.work.copying) Text("Copying the file…")
                        if (job != null) JobLine(job, library.work.progress?.takeIf { it.entry == id }?.percent, audio.chosen != null)
                    }
                },
            )
            Column(Modifier.padding(horizontal = 4.dp)) {
                if (job is JobState.Failed) TextButton({ library.changeJobs { it.retry(id) } }) { Text("Try again") }
                if (job != null) TextButton({ library.changeJobs { it.cancel(listOf(id)) } }) { Text("Cancel") }
                else if (audio.chosen != null) TextButton(enabled = id !in library.work.copying, onClick = {
                    val agreed = listOfNotNull(entry.audioHash.takeIf { entry.hasRecording })
                    val start = { library.changeJobs { it.align(listOf(id), agreed) } }
                    if (agreed.isEmpty()) start() else losing = Losing(1, start)
                }) { Text("Align") }
                else TextButton(
                    { if (entry.hasRecording) losing = Losing(1) { generate(entry.audioHash) } else generate(null) }, enabled = entry.textLength > 0u,
                ) { Text(if (entry.audioHash == null) "Generate" else "Generate again") }
                TextButton({ pick(entry, true) }, enabled = entry.textLength > 0u && id !in library.work.copying) {
                    Text(if (audio.chosen == null) "Align with audio file…" else "Choose another file…")
                }
                if (audio.chosen != null) TextButton({ library.changeJobs { it.forgetFile(id) } }, enabled = id !in library.work.copying) { Text(entry.forgetTitle(isInBook)) }
                if (audio.canRemoveAudio) TextButton({ removing = audio }, enabled = library.canRemoveAudio(audio)) { Text(entry.removeTitle) }
            }
            removing?.let { AskToRemoveAudio(listOf(it), { removing = null }) }
            losing?.let { AskToLoseRecordings(it.count, { losing = null }, it.replace) }
        }
    }
}

/** A button with a menu. An item closes it and then does what it is for: `act`. */
@Composable
private fun Menu(name: String, icon: Int, items: @Composable (act: (() -> Unit) -> Unit) -> Unit) {
    var isOpen by remember { mutableStateOf(false) }
    Box {
        IconButton({ isOpen = true }) { Icon(painterResource(icon), name) }
        DropdownMenu(isOpen, { isOpen = false }) {
            items {
                isOpen = false
                it()
            }
        }
    }
}

@Composable
private fun Item(text: String, isEnabled: Boolean = true, act: () -> Unit) = DropdownMenuItem({ Text(text) }, act, enabled = isEnabled)

/** What gives a chosen file up: then the audio it has stays, or it is spoken. */
private fun Entry.forgetTitle(isInBook: Boolean) = if (isInBook && !hasRecording) "Use the book's voice" else "Remove the chosen file"

private val ChosenFile.text get() = if (format.tempo == 1.0) name else "$name · ${named(format.tempo)}"

val Entry.hasRecording get() = audioOrigin is AudioOrigin.UserFile

/** What audio there is, and what it was made with. */
fun Entry.audioText(isOutdated: Boolean, facts: ModelsModel.Facts?): String {
    val made = when (val origin = audioOrigin) {
        null -> return if (textLength == 0u) "No text" else "No audio"
        is AudioOrigin.Generated -> "${origin.voice.substringAfter(':')} · ${named(facts?.speed(Speech(origin.voice, origin.speed)) ?: origin.speed)}"
        is AudioOrigin.UserFile -> "Your recording · ${origin.name}"
    }
    return when (audio) {
        AudioState.Missing -> "Not on this device · $made"
        AudioState.None, is AudioState.Here -> if (isOutdated) "Outdated · $made" else made
    }
}

/** What it waits for, or why it failed. */
private fun JobState.text(context: Context) = when (this) {
    JobState.Waiting, is JobState.Working -> "Waiting for its turn"
    is JobState.NoModel -> "Its model is not on this device yet"
    is JobState.Failed -> when (val reason = v1) {
        JobFailure.NothingToSay -> "There is nothing to say in this text"
        JobFailure.OtherRecording -> "The recording does not say this text"
        is JobFailure.Directives -> "The directives of the text have a mistake: ${reason.v1}"
        is JobFailure.NoSpace -> "Not enough space: ${Formatter.formatFileSize(context, reason.needed.toLong())} are needed"
        is JobFailure.Other -> "It failed: ${reason.v1}"
    }
}
