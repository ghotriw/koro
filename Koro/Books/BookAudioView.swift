import KoroModels
import SwiftData
import SwiftUI
import UniformTypeIdentifiers

/// The book's audio screen (decision 12): the book's voice and speed, and for each primary chapter its source, its
/// audio, and its job; generating selected chapters, all of them or from a chapter to the end; cancelling queued
/// jobs. Opened from the book screen.
///
/// The navigation stack makes this view again on every one of its updates, and scrolling the list updates it on
/// every frame. This view holds only the book, and the content is compared by the book, so making it again does not
/// evaluate the content's body, which would hand the list all its rows to compare.
struct BookAudioView: View {
    let folder: Folder

    var body: some View {
        BookAudioContent(folder: folder).equatable()
    }
}

/// A long book has hundreds of chapters, so the screen's data is worked out outside the body, by
/// `BookAudioModel`, only when the book changes; the body hands plain row values to rows that are skipped when
/// theirs are the same. A running job's progress is read by its own row, so a progress update does not re-evaluate
/// the list. The body still follows what it observes: being equal only spares it its parent's updates.
private struct BookAudioContent: View, Equatable {
    static func == (lhs: Self, rhs: Self) -> Bool { lhs.folder.id == rhs.folder.id }

    @Environment(\.modelContext) private var modelContext
    @Environment(PlaybackSession.self) private var session
    let folder: Folder
    @State private var queue = AudioQueue.shared
    @State private var model = BookAudioModel()
    /// Only to learn when a job is added or removed: a change of a job's own fields the model sees itself.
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
        let chapters = model.chapters
        List {
            BookVoiceSection(folder: folder, outdatedChapters: model.outdatedCount)
            Section {
                ForEach(model.rows) { row in
                    BookAudioRow(
                        data: row, isSelected: selection.contains(row.id) && row.canSelect,
                        toggle: { toggleSelection(row.id) }, perform: { perform($0, row.id) }
                    )
                    .equatable()
                }
            } header: {
                Text("Chapters")
            } footer: {
                Text(model.summary)
            }
        }
        .navigationTitle("Audio")
        #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar { toolbarContent(chapters: chapters) }
        .task { model.start(folder: folder, context: modelContext) }
        .onChange(of: jobs.map(\.persistentModelID)) { model.invalidate() }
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

    private func toggleSelection(_ id: UUID) {
        if selection.contains(id) {
            selection.remove(id)
        } else {
            selection.insert(id)
        }
    }

    /// Carries out a command of a row's menu on its chapter.
    private func perform(_ command: BookAudioRowCommand, _ id: UUID) {
        guard let chapter = model.chapter(id) else { return }
        let chapters = model.chapters
        switch command {
        case .retry: queue.retry(id)
        case .cancelJob: queue.cancel(id)
        case .generate: start([chapter], in: chapters)
        case .generateAgain: queue.regenerate(chapter)
        case .generateFromHere: start(BookAudioCommands.chapters(from: id, in: chapters), in: chapters)
        case .fetch: fetch([chapter])
        case .free: free([chapter])
        case .chooseFile: fileChoice.begin(for: chapter)
        case .align: align([chapter])
        case .useBookVoice: queue.useBookVoice(for: chapter)
        }
    }

    @ToolbarContentBuilder private func toolbarContent(chapters: [Entry]) -> some ToolbarContent {
        ToolbarItem(placement: .primaryAction) {
            Menu {
                Button("Generate Selected (\(selection.count))", systemImage: "checkmark.circle") {
                    start(BookAudioCommands.chapters(selected: selection, in: chapters), in: chapters)
                }
                .disabled(!model.rows.contains { selection.contains($0.id) && $0.canGenerate })
                Button("Generate All", systemImage: "waveform.badge.plus") { start(chapters, in: chapters) }
                    .disabled(!model.canGenerateAny)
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
                Button("Select All", systemImage: "checkmark.circle") {
                    selection = Set(model.rows.filter(\.canSelect).map(\.id))
                }
                Button("Clear Selection", systemImage: "circle") { selection = [] }
                    .disabled(selection.isEmpty)
                Divider()
                Button("Cancel Queued Jobs", systemImage: "xmark", role: .destructive) {
                    queue.cancelQueuedJobs(inBook: folder)
                }
                .disabled(!model.hasJobsToCancel)
            } label: {
                Label("Generate", systemImage: "waveform.badge.plus")
            }
        }
    }

    /// Plans the command on `candidates`, asking first when it replaces audio that exists.
    private func start(_ candidates: [Entry], in chapters: [Entry]) {
        let plan = BookAudioCommands.generationPlan(for: candidates, settings: settings, modelVersion: modelVersion)
        guard !plan.isEmpty else {
            // The menus are disabled when there is nothing to take; this covers a change made since they were drawn.
            notice =
                "Nothing to generate: these chapters have current audio, have no text, or their source is an audio file."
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
                    model.invalidate()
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

/// One chapter. It is compared by its values only (the closures are not part of them), and reads its running
/// job's progress itself.
private struct BookAudioRow: View, Equatable {
    let data: BookAudioRowData
    let isSelected: Bool
    let toggle: () -> Void
    let perform: (BookAudioRowCommand) -> Void

    @State private var work = SpeechWork.shared

    static func == (lhs: BookAudioRow, rhs: BookAudioRow) -> Bool {
        lhs.data == rhs.data && lhs.isSelected == rhs.isSelected
    }

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Button(action: toggle) {
                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(isSelected ? Color.accentColor : .secondary)
            }
            .buttonStyle(.plain)
            .disabled(!data.canSelect)
            .opacity(data.canSelect ? 1 : 0.3)
            .accessibilityLabel(isSelected ? "Deselect" : "Select")

            VStack(alignment: .leading, spacing: 2) {
                Text(data.title).lineLimit(2)
                Text(data.audioLine)
                    .font(.caption)
                    .foregroundStyle(audioLineStyle)
                Text(data.sourceLine)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if let job = data.job {
                    jobLine(job)
                        .labelStyle(JobLabelStyle())
                        .font(.caption)
                        .padding(.top, 4)
                }
            }
            .alignmentGuide(.listRowSeparatorLeading) { $0[.leading] }
            Spacer(minLength: 0)
            Menu {
                BookAudioRowMenu(data: data, perform: perform)
            } label: {
                Image(systemName: "ellipsis.circle").frame(width: 32, height: 32)
            }
            .menuStyle(.button)
            .menuIndicator(.hidden)
            .buttonStyle(.plain)
        }
    }

    /// Audio that plays on this device stands out in blue, outdated audio in orange; the rest stays quiet.
    private var audioLineStyle: Color {
        switch data.status {
        case .current: .accentColor
        case .outdated: .orange
        case .none, .missing, .freed: .secondary
        }
    }

    private struct JobLabelStyle: LabelStyle {
        func makeBody(configuration: Configuration) -> some View {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                configuration.icon
                configuration.title
            }
        }
    }

    @ViewBuilder private func jobLine(_ job: BookAudioRowData.JobInfo) -> some View {
        switch job.state {
        case .queued:
            Label("Queued", systemImage: "hourglass").foregroundStyle(.secondary)
        case .running:
            let current = work.progress(of: data.id)
            let fraction = current?.fraction ?? 0
            VStack(alignment: .leading, spacing: 6) {
                if job.intent == .align {
                    let percent = current?.stagePercent.map { " \($0)%" } ?? ""
                    Label((current?.stage ?? "Aligning") + percent, systemImage: "waveform")
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                } else {
                    Label("Generating · \(Int((fraction * 100).rounded()))%", systemImage: "waveform")
                        .monospacedDigit()
                        .foregroundStyle(Color.accentColor)
                }
                ProgressView(value: fraction)
                    .progressViewStyle(.linear)
            }
        case .blocked:
            Label(job.message ?? "Blocked", systemImage: "exclamationmark.triangle")
                .foregroundStyle(.orange)
        case .failed:
            Label("Failed: \(job.message ?? "unknown error")", systemImage: "xmark.octagon")
                .foregroundStyle(.red)
        }
    }
}

/// The commands of a chapter's menu, chosen from the row's values.
private struct BookAudioRowMenu: View {
    let data: BookAudioRowData
    let perform: (BookAudioRowCommand) -> Void

    var body: some View {
        if let job = data.job {
            if job.state == .failed {
                Button("Retry", systemImage: "arrow.clockwise") { perform(.retry) }
            }
            Button("Cancel Job", systemImage: "xmark", role: .destructive) { perform(.cancelJob) }
        } else if data.source == .book {
            switch data.status {
            case .none:
                Button("Generate", systemImage: "waveform.badge.plus") { perform(.generate) }
                    .disabled(!data.canGenerate)
            case .outdated, .current, .missing, .freed:
                Button("Generate Again", systemImage: "arrow.clockwise") { perform(.generateAgain) }
            }
        }
        Button("Generate from Here to the End", systemImage: "arrow.down.to.line") { perform(.generateFromHere) }
            .disabled(!data.canGenerateFromHere)
        Divider()
        if data.status == .freed {
            Button("Fetch from Another Device", systemImage: "arrow.down.circle") { perform(.fetch) }
        }
        if data.status == .current || data.status == .outdated, data.hasGeneratedAudio {
            Button("Free Audio on This Device", systemImage: "trash") { perform(.free) }
        }
        Button("Choose File…", systemImage: "doc.badge.plus") { perform(.chooseFile) }
        if data.job == nil, data.source == .userFile, data.hasChosenFile {
            Button("Align with the Chosen File", systemImage: "waveform") { perform(.align) }
        }
        if data.source == .userFile {
            Button("Use the Book's Voice", systemImage: "person.wave.2") { perform(.useBookVoice) }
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
    /// The speed shown while the slider is dragged, not yet the book's.
    @State private var draftSpeed: Double?
    @State private var isDraggingSpeed = false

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

        // While the slider is dragged its speed stays here: each step written to the book would be a new dated
        // setting to sync, a save, and a rebuild of the whole book's rows. The book takes the speed when the drag
        // ends; a change made without a drag (the keyboard, VoiceOver) is taken at once.
        AudioSpeedSection(
            speed: Binding(
                get: { draftSpeed ?? settings.speed },
                set: { speed in
                    if isDraggingSpeed { draftSpeed = speed } else { change(voice: nil, speed: speed) }
                }),
            speeds: engine == .phonon ? PhononSpeed.steps.map(\.speed) : AudioSpeedSection.continuousSpeeds,
            onEditingChanged: { editing in
                isDraggingSpeed = editing
                guard !editing, let speed = draftSpeed else { return }
                draftSpeed = nil
                change(voice: nil, speed: speed)
            })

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

    /// The engine's last or default voice and its last speed (read from the app's memory, never written), as
    /// `SpeechSettings` picks them: the old engine's speed may be a step the new one does not have.
    private func switchEngine(to kind: SpeechEngineKind) {
        guard kind != engine else { return }
        guard let choice = RememberedSpeech.switchTo(kind, available: tts.voices(for: kind)) else { return }
        change(voice: choice.voice, speed: choice.speed)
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
    /// that showing the picker never changes the book. While the engine's list is empty, because its voices are still
    /// loading or the engine is not installed (the model row below says so), the book's voice shows by name alone.
    static func options(stored: String, available: [TTSService.VoiceInfo]) -> [Option] {
        var options = available.map { Option(id: $0.id, label: $0.displayName) }
        if !options.contains(where: { $0.id == stored }) {
            let name = PhononVoices.name(fromVoiceID: stored) ?? TTSService.VoiceInfo.kokoro(id: stored).name
            options.insert(Option(id: stored, label: available.isEmpty ? name : "\(name) (unavailable)"), at: 0)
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
