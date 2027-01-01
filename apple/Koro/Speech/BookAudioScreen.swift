import KoroBindings
import SwiftUI

/// The audio of a book: its voice, and for each chapter what there is and what is being made. Nothing is made until the user asks.
struct BookAudioScreen: View {
    let id: String
    let work: WorkModel

    @Environment(LibraryModel.self) private var library
    @Environment(WindowModel.self) private var window
    @State private var page: BookAudio?
    @State private var selection: Set<String> = []
    /// What waits for a yes, since it replaces audio.
    @State private var replacing: Request?
    @State private var losing: LosesRecording?
    @State private var removing: RemovesAudio?
    @State private var picker = RecordingPicker()

    private struct Request {
        let entries: [String]
        let count: Int
        let replaced: Int
    }

    /// The page is asked for again when one of these is another one.
    private struct Version: Equatable {
        let entries: Int
        let jobs: Int
        let book: Speech?
        let app: Speech
    }

    var body: some View {
        List {
            if let page {
                if let models = library.models {
                    VoiceSection(
                        voice: page.speech, voices: models.facts.voices, speeds: models.facts.speeds[page.speech.voice] ?? [page.speech.speed],
                        footer: page.voiceNote
                    ) { speech in library.change(in: window) { [id] in try $0.setSpeech(id: id, speech: speech) } }
                    .koroRow()
                    MissingModelsOfJobs(jobs: page.chapters.compactMap(\.job), models: models)
                        .koroRow()
                }
                Section {
                    ForEach(page.chapters, id: \.entry.id) { chapter in
                        ChapterRow(
                            chapter: chapter, percent: work.percent(of: chapter.entry.id), isCopying: work.copying.contains(chapter.entry.id),
                            isSelected: selection.contains(chapter.entry.id), canRemoveAudio: library.canRemoveAudio(of: chapter),
                            speed: spoken(chapter.entry), toggle: { selection.formSymmetricDifference([chapter.entry.id]) },
                            act: { act($0, on: chapter.entry.id) }
                        )
                        .equatable()
                    }
                } header: {
                    Text("Chapters")
                } footer: {
                    Text(page.summary)
                }
                .koroRow()
            }
        }
        .koroControls()
        .koroPage()
        .navigationTitle("Audio")
        .inlineTitle()
        .toolbar { if let page { ToolbarItem(placement: .primaryAction) { menu(page) } } }
        .task(
            id: Version(
                entries: library.entryRevision, jobs: work.revision, book: library.folder(id)?.speech, app: library.player.voice)
        ) { await load() }
        .alert("Replace the audio?", isPresented: .isSet($replacing), presenting: replacing) { request in
            Button("Cancel", role: .cancel) {}
            Button("Generate \(request.count) Chapters") { generate(request.entries) }
        } message: {
            Text("\($0.replaced) of these chapters have audio with another voice, speed or model. It plays until the new one is ready.")
        }
        .asksToLoseRecording($losing)
        .asksToRemoveAudio($removing)
        .picksRecording(picker)
    }

    private func load() async {
        let voice = library.player.voice
        await library.attempt(in: window) { page = try await work.ask { [id] in try $0.bookAudio(book: id, app: voice) } }
    }

    private func spoken(_ entry: Entry) -> Double? { library.models?.facts.speed(of: entry) }

    private func menu(_ page: BookAudio) -> some View {
        Menu("Generate", systemImage: "waveform.badge.plus") {
            let chosen = page.chapters.filter { selection.contains($0.entry.id) }
            Button("Generate Selected (\(chosen.count))") { ask(chosen) }.disabled(!chosen.contains(where: \.isNeeded))
            Button("Generate All") { ask(page.chapters) }.disabled(!page.chapters.contains(where: \.isNeeded))
            Button("Align the Chosen Files") { align(page.chapters.filter(\.isToAlign)) }
                .disabled(!page.chapters.contains(where: \.isToAlign) || page.chapters.contains { work.copying.contains($0.entry.id) })
            Divider()
            Button("Select All") { selection = Set(page.chapters.map(\.entry.id)) }
            Button("Clear Selection") { selection = [] }.disabled(selection.isEmpty)
            Divider()
            let jobs = page.chapters.filter { $0.job != nil }.map(\.entry.id)
            Button("Cancel All", role: .destructive) { change { try $0.cancel(entries: jobs) } }.disabled(jobs.isEmpty)
            let removed = chosen.filter { library.canRemoveAudio(of: $0) && !$0.entry.hasRecording }
            Button("Remove Selected Audio (\(removed.count))…", role: .destructive) { remove(chosen.filter { !$0.entry.hasRecording }) }.disabled(removed.isEmpty)
        }
    }

    /// With the page there is now: a row that looks the same keeps the action it had.
    private func act(_ command: ChapterRow.Command, on id: String) {
        guard let page, let chapter = page.chapters.first(where: { $0.entry.id == id }) else { return }
        switch command {
        case .generate: ask([chapter])
        case .generateAgain:
            if chapter.entry.hasRecording {
                losing = LosesRecording(count: 1) { again(chapter.entry, agreed: chapter.entry.audioHash) }
            } else {
                again(chapter.entry, agreed: nil)
            }
        case .generateFromHere: ask(Array(page.chapters.drop { $0.entry.id != id }))
        case .retry: change { try $0.retry(entry: id) }
        case .cancel: change { try $0.cancel(entries: [id]) }
        case .chooseFile: picker.open(for: chapter.entry, aligns: false)
        case .align: align([chapter])
        case .forgetFile: change { try $0.forgetFile(entry: id) }
        case .removeAudio: remove([chapter])
        }
    }

    private func remove(_ chapters: [ChapterAudio]) {
        removing = RemovesAudio(chapters, library: library) { selection = [] }
    }

    /// Asks first when some of them have a recording already.
    private func align(_ chapters: [ChapterAudio]) {
        let entries = chapters.map(\.entry.id)
        let agreed = chapters.map(\.entry).filter(\.hasRecording).compactMap(\.audioHash)
        let start = { change { _ = try $0.align(entries: entries, agreed: agreed) } }
        if agreed.isEmpty { start() } else { losing = LosesRecording(count: agreed.count, replace: start) }
    }

    /// Asks first when some of them have audio. The core gets all that were asked for and passes over what needs nothing: one chapter goes before
    /// whole books, and the rest of a book is no single chapter.
    private func ask(_ chapters: [ChapterAudio]) {
        let needed = chapters.filter(\.isNeeded)
        let request = Request(entries: chapters.map(\.entry.id), count: needed.count, replaced: needed.count(where: \.isOutdated))
        if request.replaced > 0 { replacing = request } else { generate(request.entries) }
    }

    private func generate(_ entries: [String]) {
        let voice = library.player.voice
        selection = []
        change { _ = try $0.generate(entries: entries, app: voice) }
    }

    /// `agreed` is the recording that the user was asked about.
    private func again(_ entry: Entry, agreed: String?) {
        let voice = library.player.voice
        change { try $0.generateAgain(entry: entry.id, speech: voice, agreed: agreed) }
    }

    private func change(_ work: @escaping @Sendable (any KoroWorkProtocol) throws -> Void) { library.changeJobs(in: window, work) }
}

/// One chapter, compared by what it shows: a long book has hundreds, and the progress comes often.
private struct ChapterRow: View, Equatable {
    enum Command { case generate, generateAgain, generateFromHere, retry, cancel, chooseFile, align, forgetFile, removeAudio }

    let chapter: ChapterAudio
    let percent: Int?
    /// Another window can have chosen a file.
    let isCopying: Bool
    let isSelected: Bool
    let canRemoveAudio: Bool
    /// The one it was made with.
    let speed: Double?
    let toggle: () -> Void
    let act: (Command) -> Void

    nonisolated static func == (one: Self, other: Self) -> Bool {
        one.chapter == other.chapter && one.percent == other.percent && one.isCopying == other.isCopying && one.isSelected == other.isSelected
            && one.canRemoveAudio == other.canRemoveAudio && one.speed == other.speed
    }

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Button(action: toggle) {
                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle").foregroundStyle(isSelected ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
            }
            .accessibilityLabel(isSelected ? "Deselect" : "Select")
            VStack(alignment: .leading, spacing: 2) {
                Text(chapter.entry.title.isEmpty ? "Untitled" : chapter.entry.title).lineLimit(2)
                Text(chapter.entry.audioText(isOutdated: chapter.isOutdated, speed: speed)).font(.caption)
                    .foregroundStyle(chapter.isOutdated ? AnyShapeStyle(.orange) : AnyShapeStyle(.secondary))
                if let chosen = chapter.chosen { Text("File: \(chosen.text)").font(.caption).foregroundStyle(.secondary).lineLimit(2) }
                if let job = chapter.job { JobLine(job: job, percent: percent, isAlignment: chapter.chosen != nil).padding(.top, 2) }
            }
            Spacer(minLength: 0)
            Menu {
                commands
            } label: {
                Image(systemName: "ellipsis.circle").frame(width: 32, height: 32)
            }
            .menuIndicator(.hidden)
            .fixedSize()
            .accessibilityLabel("More")
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder private var commands: some View {
        if let job = chapter.job {
            if case .failed = job { Button("Try Again", systemImage: "arrow.clockwise") { act(.retry) } }
            Button("Cancel", systemImage: "xmark", role: .destructive) { act(.cancel) }
        } else if chapter.chosen != nil {
            Button("Align", systemImage: "waveform") { act(.align) }.disabled(isCopying)
        } else if chapter.entry.audioHash == nil {
            Button("Generate", systemImage: "waveform.badge.plus") { act(.generate) }.disabled(!chapter.isNeeded)
        } else {
            Button("Generate Again", systemImage: "arrow.clockwise") { act(.generateAgain) }
        }
        Button("Generate from Here to the End", systemImage: "arrow.down.to.line") { act(.generateFromHere) }
        Divider()
        Button("Choose File…", systemImage: "doc.badge.plus") { act(.chooseFile) }.disabled(chapter.entry.textLength == 0 || isCopying)
        if chapter.chosen != nil {
            Button(chapter.entry.forgetTitle(isInBook: true), systemImage: "person.wave.2") { act(.forgetFile) }.disabled(isCopying)
        }
        if chapter.canRemoveAudio {
            Divider()
            // Disabled while it plays.
            Button(chapter.entry.removeTitle, systemImage: "trash", role: .destructive) { act(.removeAudio) }.disabled(!canRemoveAudio)
        }
    }
}

/// How far a job is.
struct JobLine: View {
    let job: JobState
    /// Of what is made at this moment.
    let percent: Int?
    var isAlignment = false

    var body: some View {
        if let percent, !isFailed {
            VStack(alignment: .leading, spacing: 4) {
                Text(isAlignment ? "Aligning, \(percent)%" : "Generating, \(percent)%").monospacedDigit()
                ProgressView(value: Double(percent), total: 100)
            }
            .font(.caption)
        } else {
            Text(job.text).font(.caption).foregroundStyle(isFailed ? AnyShapeStyle(.red) : AnyShapeStyle(.secondary))
        }
    }

    private var isFailed: Bool { if case .failed = job { true } else { false } }
}

/// The model that jobs wait for, with its download.
private struct MissingModelsOfJobs: View {
    let jobs: [JobState]
    let models: ModelsModel

    var body: some View {
        ForEach(models.facts.names.filter { jobs.contains(.noModel(model: $0)) }, id: \.self) { name in
            Section { ModelRow(name: name, models: models) } footer: { Text("The chapters wait for it.") }
        }
    }
}

/// The audio of one entry that is no part of a whole book: "Generate Audio…".
struct EntryAudioSheet: View {
    let id: String
    let work: WorkModel

    @Environment(LibraryModel.self) private var library
    @Environment(WindowModel.self) private var window
    @Environment(\.dismiss) private var dismiss
    @State private var shown: EntryAudio?
    @State private var chosen: Speech?
    @State private var losing: LosesRecording?
    @State private var removing: RemovesAudio?
    @State private var picker = RecordingPicker()

    private struct Version: Equatable {
        let entries: Int
        let jobs: Int
        let app: Speech
    }

    var body: some View {
        NavigationStack {
            Form {
                if let shown {
                    if let models = library.models {
                        if !shown.isInBook, shown.audio.chosen == nil {
                            // A job keeps the voice it was asked for with.
                            let hasJob = shown.audio.job != nil
                            let voice = hasJob ? shown.speech : chosen ?? shown.speech
                            VoiceSection(
                                voice: voice, voices: models.facts.voices, speeds: models.facts.speeds[voice.voice] ?? [voice.speed],
                                footer: "For the audio of this text alone."
                            ) { chosen = $0 }
                            .disabled(hasJob)
                        }
                        MissingModelsOfJobs(jobs: [shown.audio.job].compactMap(\.self), models: models)
                    }
                    audio(shown.audio)
                    recording(shown)
                }
            }
            .koroControls()
            .editorSize(height: 460)
            .navigationTitle("Audio")
            .inlineTitle()
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } } }
        }
        .task(id: Version(entries: library.entryRevision, jobs: work.revision, app: library.player.voice)) { await load() }
        .asksToLoseRecording($losing)
        .asksToRemoveAudio($removing)
        .picksRecording(picker)
    }

    private func audio(_ audio: ChapterAudio) -> some View {
        Section {
            LabeledContent(
                "Audio", value: audio.entry.audioText(isOutdated: audio.isOutdated, speed: library.models?.facts.speed(of: audio.entry)))
            if let job = audio.job {
                JobLine(job: job, percent: work.percent(of: id), isAlignment: audio.chosen != nil)
                if case .failed = job { Button("Try Again") { change { [id] in try $0.retry(entry: id) } } }
                Button("Cancel", role: .destructive) { change { [id] in try $0.cancel(entries: [id]) } }
            } else if audio.chosen != nil {
                Button("Align") {
                    let agreed = audio.entry.hasRecording ? [audio.entry.audioHash].compactMap(\.self) : []
                    let start = { change { [id] in _ = try $0.align(entries: [id], agreed: agreed) } }
                    if agreed.isEmpty { start() } else { losing = LosesRecording(count: 1, replace: start) }
                }
                .disabled(work.copying.contains(id))
            } else {
                Button(audio.entry.audioHash == nil ? "Generate" : "Generate Again") {
                    if audio.entry.hasRecording {
                        losing = LosesRecording(count: 1) { generate(audio.entry, agreed: audio.entry.audioHash) }
                    } else {
                        generate(audio.entry, agreed: nil)
                    }
                }
                .disabled(audio.entry.textLength == 0)
            }
            if audio.canRemoveAudio {
                Button(audio.entry.removeTitle, role: .destructive) { removing = RemovesAudio([audio], library: library) }
                    .disabled(!library.canRemoveAudio(of: audio))
            }
        }
    }

    private func recording(_ shown: EntryAudio) -> some View {
        Section {
            if let chosen = shown.audio.chosen {
                LabeledContent("File", value: chosen.text)
                Button("Choose Another File…") { picker.open(for: shown.audio.entry, aligns: true) }
                Button(shown.audio.entry.forgetTitle(isInBook: shown.isInBook)) { change { [id] in try $0.forgetFile(entry: id) } }
            } else {
                Button("Align with Audio File…") { picker.open(for: shown.audio.entry, aligns: true) }
                    .disabled(shown.audio.entry.textLength == 0)
            }
        } header: {
            Text("Your Recording")
        } footer: {
            Text("A recording that reads this text. Its words are found, and the text follows it.")
        }
        .disabled(work.copying.contains(id))
    }

    private func load() async {
        let voice = library.player.voice
        await library.attempt(in: window) {
            do {
                shown = try await work.ask { [id] in try $0.entryAudio(entry: id, app: voice) }
            } catch LibraryError.EntryDeleted {
                dismiss()
            }
        }
    }

    private func generate(_ entry: Entry, agreed: String?) {
        guard let shown else { return }
        let voice = chosen ?? shown.speech
        change { try $0.generateAgain(entry: entry.id, speech: voice, agreed: agreed) }
    }

    private func change(_ work: @escaping @Sendable (any KoroWorkProtocol) throws -> Void) { library.changeJobs(in: window, work) }
}

/// Audio that the user is asked about before it is removed.
private struct RemovesAudio {
    let count: Int
    let isRecording: Bool
    /// One of those asked for plays, and is left.
    let leavesPlaying: Bool
    let remove: @MainActor () -> Void

    /// Recordings are only removed one by one.
    @MainActor init(_ chapters: [ChapterAudio], library: LibraryModel, done: @escaping @MainActor () -> Void = {}) {
        let removed = chapters.filter(library.canRemoveAudio)
        let agreed = removed.map(\.entry).compactMap { entry in
            entry.audioHash.map { AgreedAudio(entry: entry.id, hash: $0, isRecording: entry.hasRecording) }
        }
        count = agreed.count
        isRecording = removed.contains(where: \.entry.hasRecording)
        leavesPlaying = chapters.count(where: \.canRemoveAudio) > removed.count
        remove = {
            library.removeAudio(agreed)
            done()
        }
    }

    var title: LocalizedStringKey {
        if isRecording { "Delete your recording?" } else if count == 1 { "Remove the audio?" } else { "Remove the audio of \(count) chapters?" }
    }

    var message: LocalizedStringKey {
        if isRecording { return "Koro cannot bring it back." }
        return leavesPlaying ? "You can generate it again. The chapter that is playing keeps its audio." : "You can generate it again."
    }
}

extension View {
    fileprivate func asksToRemoveAudio(_ removing: Binding<RemovesAudio?>) -> some View {
        alert(removing.wrappedValue?.title ?? "", isPresented: .isSet(removing), presenting: removing.wrappedValue) { removing in
            Button("Cancel", role: .cancel) {}
            Button(removing.isRecording ? "Delete Recording" : "Remove Audio", role: .destructive, action: removing.remove)
        } message: {
            Text($0.message)
        }
    }
}

extension ChapterAudio {
    /// "Align the Chosen Files" takes it. One that failed is tried again by itself.
    fileprivate var isToAlign: Bool { chosen != nil && job == nil }
}

extension ChosenFile {
    fileprivate var text: String { format.tempo == 1 ? name : "\(name) · \(format.tempo.formatted())×" }
}

extension BookAudio {
    fileprivate var voiceNote: LocalizedStringKey {
        chapters.contains(where: \.isOutdated)
            ? "Some chapters have audio with another voice, speed or model. It plays until you generate it again."
            : "Another voice or speed makes the generated audio outdated. Nothing is made until you ask."
    }

    fileprivate var summary: String {
        // Those that can have audio: a cover has no text.
        let all = chapters.filter { $0.entry.textLength > 0 || $0.entry.audioHash != nil }
        let ready = all.count { if case .here = $0.entry.audio { !$0.isOutdated } else { false } }
        return String(localized: "\(ready) of \(all.count) chapters are ready")
    }
}

extension Entry {
    /// What gives a chosen file up: then the audio it has stays, or it is spoken.
    fileprivate func forgetTitle(isInBook: Bool) -> LocalizedStringKey { isInBook && !hasRecording ? "Use the Book's Voice" : "Remove the Chosen File" }

    fileprivate var removeTitle: LocalizedStringKey { hasRecording ? "Delete Recording…" : "Remove Audio…" }

    var hasRecording: Bool { if case .userFile = audioOrigin { true } else { false } }

    /// What audio there is, and what it was made with. `speed` is that of the engine: the library keeps it in steps.
    func audioText(isOutdated: Bool, speed: Double?) -> String {
        guard let audioOrigin else { return textLength == 0 ? String(localized: "No text") : String(localized: "No audio") }
        let made =
            switch audioOrigin {
            case .generated(let voice, let kept, _): "\(voice.split(separator: ":").last ?? "") · \((speed ?? kept).formatted())×"
            case .userFile(let name): String(localized: "Your recording · \(name)")
            }
        return switch audio {
        case .missing: String(localized: "Not on this device · \(made)")
        case .none, .here: isOutdated ? String(localized: "Outdated · \(made)") : made
        }
    }
}

extension JobState {
    /// What it waits for, or why it failed.
    var text: String {
        switch self {
        case .waiting, .working: String(localized: "Waiting for its turn")
        case .noModel: String(localized: "Its model is not on this device yet")
        case .failed(.nothingToSay): String(localized: "There is nothing to say in this text")
        case .failed(.otherRecording): String(localized: "The recording does not say this text")
        case .failed(.directives(let reason)): String(localized: "The directives of the text have a mistake: \(reason)")
        case .failed(.noSpace(let needed)):
            String(localized: "Not enough space: \(Int64(clamping: needed).formatted(.byteCount(style: .file))) are needed")
        case .failed(.other(let reason)): String(localized: "It failed: \(reason)")
        }
    }
}
