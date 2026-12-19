import KoroModels
import SwiftData
import SwiftUI
import UniformTypeIdentifiers

/// The book's audio screen (decision 12): the book's voice and speed, and for each primary chapter its source, its
/// audio, and its job; generating selected chapters, all of them or from a chapter to the end; cancelling queued
/// jobs. Opened from the book screen.
///
/// A long book has hundreds of chapters, so what each needs is worked out once per evaluation of the body: the
/// status of every chapter (it hashes the speech input) and the speech rate for the estimates. A running job's
/// progress is read by its own row, so a progress update does not re-evaluate the list.
struct BookAudioView: View {
    @Environment(\.modelContext) private var modelContext
    @Environment(PlaybackSession.self) private var session
    let folder: Folder
    @State private var queue = AudioQueue.shared
    @ObservedObject private var tts = TTSService.shared
    @Query private var jobs: [AudioJob]

    @State private var selection: Set<UUID> = []
    @State private var confirmation: Confirmation?
    @State private var notice: String?
    /// The chapter a file is being chosen for, and whether the picker shows.
    @State private var fileChoice = ChapterFileChoice()

    init(folder: Folder) {
        self.folder = folder
        let id = folder.id
        _jobs = Query(filter: #Predicate<AudioJob> { $0.folderID == id })
    }

    /// A command waiting for the user's yes, because it replaces audio that exists.
    private struct Confirmation: Identifiable {
        let id = UUID()
        let plan: GenerationPlan
    }

    private var settings: BookSpeechSettings? { folder.speechSettings }

    private func modelVersion(_ kind: SpeechEngineKind) -> String { kind.modelVersion }

    var body: some View {
        let chapters = folder.primaryChapters
        let settings = settings
        // Once for the whole body.
        let versions = Dictionary(uniqueKeysWithValues: SpeechEngineKind.allCases.map { ($0, $0.modelVersion) })
        let statuses = Dictionary(
            chapters.map { chapter in
                (chapter.id, chapter.audioStatus(settings: settings, modelVersion: { versions[$0] ?? "" }))
            }, uniquingKeysWith: { first, _ in first })
        let jobsByChapter = Dictionary(jobs.map { ($0.entryID, $0) }, uniquingKeysWith: { first, _ in first })
        let needsEstimate = statuses.values.contains(.none)
        let charactersPerSecond =
            needsEstimate
            ? SpeechSpace.charactersPerSecond(in: modelContext) : SpeechSpace.defaultCharactersPerSecond
        let outdated = chapters.filter { $0.audioSource == .book && statuses[$0.id] == .outdated }.count

        List {
            BookVoiceSection(folder: folder, outdatedChapters: outdated)
            Section {
                ForEach(chapters) { chapter in
                    BookAudioRow(
                        chapter: chapter, status: statuses[chapter.id] ?? .none, job: jobsByChapter[chapter.id],
                        speed: settings?.speed ?? 1, charactersPerSecond: charactersPerSecond,
                        isSelected: selection.contains(chapter.id),
                        toggle: {
                            if selection.contains(chapter.id) {
                                selection.remove(chapter.id)
                            } else {
                                selection.insert(chapter.id)
                            }
                        },
                        menu: {
                            rowMenu(
                                for: chapter, status: statuses[chapter.id] ?? .none, job: jobsByChapter[chapter.id],
                                chapters: chapters)
                        })
                }
            } header: {
                Text("Chapters")
            } footer: {
                Text(summary)
            }
        }
        .navigationTitle("Audio")
        #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar { toolbarContent(chapters: chapters) }
        // The importer clears `isPresented` before it calls the completion, so the chapter is kept apart from it.
        .fileImporter(
            isPresented: $fileChoice.isPresented, allowedContentTypes: [.audio], allowsMultipleSelection: false
        ) { result in
            guard let chapter = fileChoice.finish() else { return }
            choose(result.map { $0.first }, for: chapter)
        } onCancellation: {
            fileChoice.cancel()
        }
        .confirmationDialog(
            "Replace existing audio?",
            isPresented: Binding(get: { confirmation != nil }, set: { if !$0 { confirmation = nil } }),
            titleVisibility: .visible, presenting: confirmation
        ) { confirmation in
            Button("Generate \(confirmation.plan.count) Chapters") { run(confirmation.plan, in: chapters) }
            Button("Cancel", role: .cancel) {}
        } message: { confirmation in
            Text(
                "\(confirmation.plan.replace.count) existing audio files made with other settings will be replaced when their chapters are generated."
            )
        }
        .alert(
            "Audio", isPresented: Binding(get: { notice != nil }, set: { if !$0 { notice = nil } }),
            presenting: notice
        ) { _ in
            Button("OK", role: .cancel) {}
        } message: {
            Text($0)
        }
    }

    // MARK: Menus and commands

    @ViewBuilder private func rowMenu(
        for chapter: Entry, status: ChapterAudioStatus, job: AudioJob?, chapters: [Entry]
    ) -> some View {
        if let job {
            if job.state == .failed {
                Button("Retry", systemImage: "arrow.clockwise") { queue.retry(chapter.id) }
            }
            Button("Cancel Job", systemImage: "xmark", role: .destructive) { queue.cancel(chapter.id) }
        } else if chapter.audioSource == .book {
            switch status {
            case .none:
                Button("Generate", systemImage: "waveform.badge.plus") { start([chapter], in: chapters) }
            case .outdated, .current, .missing, .freed:
                Button("Generate Again", systemImage: "arrow.clockwise") { queue.regenerate(chapter) }
            }
        }
        Button("Generate from Here to the End", systemImage: "arrow.down.to.line") {
            start(BookAudioCommands.chapters(from: chapter.id, in: chapters), in: chapters)
        }
        Divider()
        if status == .freed {
            Button("Fetch from Another Device", systemImage: "arrow.down.circle") { fetch([chapter]) }
        }
        if status == .current || status == .outdated, chapter.audioOrigin?.generated != nil {
            Button("Free Audio on This Device", systemImage: "trash") { free([chapter]) }
        }
        Button("Choose File…", systemImage: "doc.badge.plus") { fileChoice.begin(for: chapter) }
        if job == nil, chapter.audioSource == .userFile, queue.chosenFile(for: chapter.id) != nil {
            Button("Align with the Chosen File", systemImage: "waveform") { align([chapter]) }
        }
        if chapter.audioSource == .userFile {
            Button("Use the Book's Voice", systemImage: "person.wave.2") { queue.useBookVoice(for: chapter) }
        }
    }

    private var summary: String {
        let queued = jobs.filter { $0.state == .queued || $0.state == .blocked }.count
        let running = jobs.filter { $0.state == .running }.count
        let failed = jobs.filter { $0.state == .failed }.count
        var parts: [String] = []
        if running > 0 { parts.append("\(running) in progress") }
        if queued > 0 { parts.append("\(queued) queued") }
        if failed > 0 { parts.append("\(failed) failed") }
        return parts.isEmpty ? "Audio is made while the app is open." : parts.joined(separator: " · ")
    }

    @ToolbarContentBuilder private func toolbarContent(chapters: [Entry]) -> some ToolbarContent {
        ToolbarItem(placement: .primaryAction) {
            Menu {
                Button("Generate Selected (\(selection.count))", systemImage: "checkmark.circle") {
                    start(BookAudioCommands.chapters(selected: selection, in: chapters), in: chapters)
                }
                .disabled(selection.isEmpty)
                Button("Generate All", systemImage: "waveform.badge.plus") { start(chapters, in: chapters) }
                Button("Align Chapters with Their Files", systemImage: "waveform") { align(chapters) }
                Button("Free Selected Audio on This Device", systemImage: "trash") {
                    free(BookAudioCommands.chapters(selected: selection, in: chapters))
                }
                .disabled(selection.isEmpty)
                Button("Fetch Selected Freed Audio", systemImage: "arrow.down.circle") {
                    fetch(BookAudioCommands.chapters(selected: selection, in: chapters))
                }
                .disabled(selection.isEmpty)
                Divider()
                Button("Select All", systemImage: "checkmark.circle") { selection = Set(chapters.map(\.id)) }
                Button("Clear Selection", systemImage: "circle") { selection = [] }
                    .disabled(selection.isEmpty)
                Divider()
                Button("Cancel Queued Jobs", systemImage: "xmark", role: .destructive) {
                    queue.cancelQueuedJobs(inBook: folder)
                }
                .disabled(!jobs.contains { $0.state != .running })
            } label: {
                Label("Generate", systemImage: "waveform.badge.plus")
            }
        }
    }

    /// Plans the command on `candidates`, asking first when it replaces audio that exists.
    private func start(_ candidates: [Entry], in chapters: [Entry]) {
        let plan = BookAudioCommands.generationPlan(for: candidates, settings: settings, modelVersion: modelVersion)
        guard !plan.isEmpty else {
            notice = "Nothing to generate: these chapters have current audio, or their source is an audio file."
            return
        }
        if plan.replace.isEmpty { run(plan, in: chapters) } else { confirmation = Confirmation(plan: plan) }
    }

    /// Copies the chosen file into the app and makes it the chapter's source. No alignment starts: "Align" does.
    private func choose(_ result: Result<URL?, Error>, for chapter: Entry) {
        switch result {
        case .failure(let error):
            notice = error.localizedDescription
        case .success(nil):
            break
        case .success(let url?):
            // An alignment queued with the earlier file does not fit the new one.
            let hadAlignment = queue.job(for: chapter.id)?.intent == .align
            Task {
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                do {
                    try await queue.chooseFile(for: chapter, from: url)
                    if hadAlignment {
                        notice =
                            "The alignment queued with the earlier file was removed. Press Align to queue it with this one."
                    }
                } catch {
                    notice = error.localizedDescription
                }
            }
        }
    }

    /// Frees the generated audio of `chapters` on this device. Audio from a file, and chapters without a file here,
    /// are left. Other devices keep theirs.
    private func free(_ chapters: [Entry]) {
        let result = BookAudioCommands.free(chapters, queue: queue, session: session)
        try? modelContext.save()
        if result.playing > 0 {
            notice = "\(result.playing) chapter is playing and was not freed."
        } else if result.freed == 0 {
            notice = "Nothing to free: only generated audio that is on this device can be freed."
        }
    }

    /// Asks for freed audio back: the next sync with a device that has it fetches it.
    private func fetch(_ chapters: [Entry]) {
        let asked = BookAudioCommands.requestFetch(chapters)
        try? modelContext.save()
        notice =
            asked == 0
            ? "Nothing to fetch: only audio freed on this device can be fetched."
            : "\(asked) chapters will be fetched at the next sync with a device that has them."
    }

    /// Queues every chapter that has a file chosen on this device.
    private func align(_ candidates: [Entry]) {
        let result = queue.queueAlignment(of: candidates)
        if result.queued + result.alreadyQueued == 0 {
            notice = "No chapter has an audio file chosen on this device. Choose a file for a chapter first."
        } else if result.alreadyQueued > 0 {
            notice = "\(result.queued) chapters queued. \(result.alreadyQueued) already had a job, which is now yours."
        }
    }

    private func run(_ plan: GenerationPlan, in chapters: [Entry]) {
        let result = queue.queue(plan, in: chapters)
        selection = []
        if result.alreadyQueued > 0 {
            notice = "\(result.queued) chapters queued. \(result.alreadyQueued) already had a job, which is now yours."
        }
    }
}

/// One chapter. It reads its running job's progress itself.
private struct BookAudioRow<MenuContent: View>: View {
    let chapter: Entry
    let status: ChapterAudioStatus
    let job: AudioJob?
    let speed: Double
    let charactersPerSecond: Double
    let isSelected: Bool
    let toggle: () -> Void
    @ViewBuilder let menu: () -> MenuContent

    @State private var queue = AudioQueue.shared
    @State private var work = SpeechWork.shared

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Button(action: toggle) {
                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(isSelected ? Color.accentColor : .secondary)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(isSelected ? "Deselect" : "Select")

            VStack(alignment: .leading, spacing: 2) {
                Text(chapter.title).lineLimit(2)
                Text(audioLine)
                    .font(.caption)
                    .foregroundStyle(status == .outdated ? .orange : .secondary)
                Text(sourceLine)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if let job { jobLine(job) }
            }
            Spacer(minLength: 0)
            Menu {
                menu()
            } label: {
                Image(systemName: "ellipsis.circle").frame(width: 32, height: 32)
            }
            .menuStyle(.button)
            .menuIndicator(.hidden)
            .buttonStyle(.plain)
        }
    }

    private var audioLine: String {
        let made = chapter.audioOrigin.map(BookAudioText.describe) ?? "No audio"
        switch status {
        case .none:
            let seconds = SpeechSpace.estimatedDuration(
                characters: chapter.renderedTextLength ?? 0, speed: speed, charactersPerSecond: charactersPerSecond)
            return "No audio · about \(BookAudioText.minutes(seconds))"
        case .current: return made
        case .outdated: return "Outdated · \(made)"
        case .missing: return "Not on this device · \(made)"
        case .freed: return "Freed on this device · \(made)"
        }
    }

    private var sourceLine: String {
        switch chapter.audioSource {
        case .book: return "Source: the book's voice"
        case .userFile:
            if let chosen = queue.chosenFile(for: chapter.id) { return "Source: \(chosen.originalName)" }
            return "Source: an audio file · choose a file on this device"
        }
    }

    @ViewBuilder private func jobLine(_ job: AudioJob) -> some View {
        switch job.state {
        case .queued:
            Label("Queued", systemImage: "hourglass").font(.caption).foregroundStyle(.secondary)
        case .running:
            let fraction = work.progress(of: chapter.id)?.fraction ?? 0
            VStack(alignment: .leading, spacing: 2) {
                Label(
                    "\(job.intent == .align ? "Aligning" : "Generating") · \(Int((fraction * 100).rounded())) %",
                    systemImage: "waveform"
                )
                .font(.caption)
                .foregroundStyle(Color.accentColor)
                ProgressView(value: fraction)
            }
        case .blocked:
            Label(job.message ?? "Blocked", systemImage: "exclamationmark.triangle")
                .font(.caption)
                .foregroundStyle(.orange)
        case .failed:
            Label("Failed: \(job.message ?? "unknown error")", systemImage: "xmark.octagon")
                .font(.caption)
                .foregroundStyle(.red)
        }
    }
}

/// The book's voice and speed. Unlike the settings of a new entry it never changes them by itself: a stored voice
/// that is not in the list is shown as unavailable and kept, and the app's per-engine memory of last voices is
/// only read. Only the user's choice sets the voice, with a new date that syncs and outdates generated audio.
private struct BookVoiceSection: View {
    @Environment(\.modelContext) private var modelContext
    let folder: Folder
    let outdatedChapters: Int
    @ObservedObject private var tts = TTSService.shared

    private var settings: BookSpeechSettings {
        folder.speechSettings ?? BookSpeechSettings.lastSelected(now: .distantPast)
    }

    private var engine: SpeechEngineKind { settings.engine }

    private var hasPhonon: Bool { !tts.phononVoices.isEmpty }

    var body: some View {
        Section("Voice") {
            if hasPhonon {
                Picker(
                    "Engine",
                    selection: Binding(get: { engine }, set: { switchEngine(to: $0) })
                ) {
                    ForEach(SpeechEngineKind.allCases) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented)
            }
            Picker(
                "Select Voice",
                selection: Binding(get: { settings.voice }, set: { change(voice: $0, speed: nil) })
            ) {
                ForEach(
                    BookVoiceChoices.options(stored: settings.voice, available: tts.voices(for: engine))
                ) { option in
                    Text(option.label).tag(option.id)
                }
            }
            .pickerStyle(.menu)
            if engine == .kokoro && !tts.isKokoroInstalled {
                ModelDownloadRow(modelID: "kokoro", title: "Kokoro")
            }
            if engine == .phonon && !tts.isPhononInstalled {
                ModelDownloadRow(modelID: PhononVoices.packID, title: "Phonon")
            }
        }
        // Loads the engine's voices; changes nothing in the book.
        .task(id: "\(engine.rawValue) \(tts.isKokoroInstalled) \(tts.isPhononInstalled)") {
            await tts.prepare(engine: engine)
        }
        .onDisappear { tts.scheduleIdleUnload() }

        AudioSpeedSection(
            speed: Binding(get: { settings.speed }, set: { change(voice: nil, speed: $0) }),
            speeds: engine == .phonon ? PhononSpeed.steps.map(\.speed) : AudioSpeedSection.continuousSpeeds)

        Section {
            EmptyView()
        } footer: {
            Text(
                outdatedChapters == 0
                    ? "Changing the voice or speed marks the book's generated audio outdated. Nothing is generated until you ask."
                    : "\(outdatedChapters) chapters have audio made with other settings. It keeps playing until you generate it again."
            )
        }
    }

    /// The engine's last voice (read from the app's memory, never written) or its first voice.
    private func switchEngine(to kind: SpeechEngineKind) {
        guard kind != engine else { return }
        let voices = tts.voices(for: kind)
        let remembered = UserDefaults.standard.string(forKey: kind == .phonon ? "lastPhononVoice" : "lastKokoroVoice")
        guard let voice = voices.first(where: { $0.id == remembered })?.id ?? voices.first?.id else { return }
        change(voice: voice, speed: nil)
    }

    private func change(voice: String?, speed: Double?) {
        folder.setSpeechSettings(voice: voice ?? settings.voice, speed: speed ?? settings.speed)
        try? modelContext.save()
    }
}

/// The voices the book's picker offers.
nonisolated enum BookVoiceChoices {
    struct Option: Identifiable, Equatable {
        let id: String
        let label: String
    }

    /// The available voices, and the book's own voice when it is not among them, marked unavailable and kept so
    /// that showing the picker never changes the book.
    static func options(stored: String, available: [TTSService.VoiceInfo]) -> [Option] {
        var options = available.map { Option(id: $0.id, label: $0.displayName) }
        if !options.contains(where: { $0.id == stored }) {
            let name = PhononVoices.name(fromVoiceID: stored) ?? TTSService.VoiceInfo.kokoro(id: stored).name
            options.insert(Option(id: stored, label: "\(name) (unavailable)"), at: 0)
        }
        return options
    }
}

/// Words for what the audio was made with.
nonisolated enum BookAudioText {
    static func describe(_ origin: AudioOrigin) -> String {
        switch origin {
        case .generated(let generated):
            let voice =
                PhononVoices.name(fromVoiceID: generated.voice)
                ?? TTSService.VoiceInfo.kokoro(id: generated.voice).name
            let speed = generated.speed.formatted(.number.precision(.fractionLength(0...2)))
            return "\(generated.engine.title) · \(voice) · \(speed)×"
        case .userFile(let name):
            return "Audio file · \(name)"
        }
    }

    static func minutes(_ seconds: TimeInterval) -> String {
        let minutes = Int((seconds / 60).rounded())
        return minutes < 1
            ? "under a minute" : minutes < 90 ? "\(minutes) min" : "\(minutes / 60) h \(minutes % 60) min"
    }
}

/// Which chapter a file is being chosen for. The picker clears its own flag before it reports a result, so the
/// chapter lives here and is let go only when the result or a cancellation arrives.
struct ChapterFileChoice {
    private(set) var chapter: Entry?
    /// The picker's flag; the picker sets it to false by itself.
    var isPresented = false

    mutating func begin(for chapter: Entry) {
        self.chapter = chapter
        isPresented = true
    }

    /// The picker reported a result: the chapter it was for.
    mutating func finish() -> Entry? {
        defer {
            chapter = nil
            isPresented = false
        }
        return chapter
    }

    /// The picker was dismissed without a result.
    mutating func cancel() {
        chapter = nil
        isPresented = false
    }
}
