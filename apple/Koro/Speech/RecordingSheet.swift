import KoroBindings
import SwiftUI
import UniformTypeIdentifiers

/// How recordings are encoded, as the user has set it for all that are chosen from now on.
enum RecordingSettings {
    static let bitRateKey = "recordingBitRate"
    static let stereoKey = "recordingIsStereo"
    static let bitRates = [32, 48, 64, 80, 96, 128, 160, 192]
    static let usualBitRate = 64

    static func format(tempo: Double, in settings: UserDefaults = .standard) -> RecordingFormat {
        let kept = settings.integer(forKey: bitRateKey)
        let bitRate = bitRates.contains(kept) ? kept : usualBitRate
        return RecordingFormat(tempo: tempo, bitRate: UInt32(bitRate) * 1000, isStereo: settings.bool(forKey: stereoKey))
    }
}

struct RecordingSettingsSection: View {
    @AppStorage(RecordingSettings.bitRateKey) private var bitRate = RecordingSettings.usualBitRate
    @AppStorage(RecordingSettings.stereoKey) private var isStereo = false

    var body: some View {
        Section {
            Picker("Bit Rate", selection: $bitRate) {
                ForEach(RecordingSettings.bitRates, id: \.self) { Text("\($0) kbit/s").tag($0) }
            }
            Toggle("Stereo", isOn: $isStereo)
        } header: {
            Text("Your Recordings")
        } footer: {
            Text("About \(Int((Double(bitRate) * 0.45).rounded())) MB an hour, for files you choose from now on.")
        }
    }
}

/// Picks an audio file for an entry, and then asks how to use it. One for each view that offers it, with `picksRecording`.
@Observable
final class RecordingPicker {
    struct Picked: Identifiable {
        let id = UUID()
        let entry: Entry
        let file: URL
        /// It is aligned at once. In a book the user chooses files for several chapters first.
        let aligns: Bool
    }

    var isOpen = false
    var picked: Picked?
    /// The importer clears `isOpen` before it tells what was picked, so this is kept apart.
    @ObservationIgnored private var asked: (entry: Entry, aligns: Bool)?

    func open(for entry: Entry, aligns: Bool) {
        asked = (entry, aligns)
        isOpen = true
    }

    func take(_ file: URL) {
        if let asked { picked = Picked(entry: asked.entry, file: file, aligns: asked.aligns) }
        asked = nil
    }
}

extension View {
    func picksRecording(_ picker: RecordingPicker) -> some View { modifier(PicksRecording(picker: picker)) }
}

private struct PicksRecording: ViewModifier {
    @Bindable var picker: RecordingPicker
    @Environment(LibraryModel.self) private var library
    @Environment(WindowModel.self) private var window

    func body(content: Content) -> some View {
        content
            .fileImporter(isPresented: $picker.isOpen, allowedContentTypes: [.audio]) { result in
                switch result {
                case .success(let file): picker.take(file)
                case .failure(let error): library.show(error.localizedDescription, in: window)
                }
            }
            .sheet(item: $picker.picked) { RecordingSheet(picked: $0) }
    }
}

/// The file that was picked for an entry, and its speed.
private struct RecordingSheet: View {
    let picked: RecordingPicker.Picked
    @Environment(LibraryModel.self) private var library
    @Environment(WindowModel.self) private var window
    @Environment(\.dismiss) private var dismiss
    @State private var tempo = 1.0
    @State private var isCopying = false
    @State private var error: String?
    @State private var losing: LosesRecording?

    var body: some View {
        NavigationStack {
            Form {
                Section(picked.entry.title.isEmpty ? "Untitled" : picked.entry.title) {
                    LabeledContent("File", value: picked.file.lastPathComponent)
                }
                TempoSection(tempo: $tempo)
                if isCopying { Section { ProgressView("Copying…") } }
            }
            .koroControls()
            .disabled(isCopying)
            .editorSize(height: 320)
            .navigationTitle("Audio File")
            .inlineTitle()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() }.disabled(isCopying) }
                ToolbarItem(placement: .confirmationAction) {
                    Button(picked.aligns ? "Align" : "Choose") {
                        if picked.aligns, picked.entry.hasRecording {
                            losing = LosesRecording(count: 1) { choose() }
                        } else {
                            choose()
                        }
                    }
                    .disabled(isCopying || library.work?.copying.contains(picked.entry.id) == true)
                }
            }
        }
        .interactiveDismissDisabled(isCopying)
        .presentationDetents([.medium, .large])
        .asksToLoseRecording($losing)
        .alert("The file was not chosen", isPresented: .isSet($error), presenting: error) { _ in } message: { Text($0) }
    }

    private func choose() {
        isCopying = true
        Task {
            defer { isCopying = false }
            do {
                try await library.chooseRecording(picked.file, for: picked.entry.id, tempo: tempo)
            } catch {
                self.error = error.text
                return
            }
            if picked.aligns {
                // The user was asked about the one the entry had then.
                let agreed = picked.entry.hasRecording ? [picked.entry.audioHash].compactMap(\.self) : []
                library.changeJobs(in: window) { [id = picked.entry.id] in _ = try $0.align(entries: [id], agreed: agreed) }
            }
            dismiss()
        }
    }
}

struct TempoSection: View {
    @Binding var tempo: Double

    var body: some View {
        Section {
            HStack {
                Slider(value: Binding { tempo } set: { tempo = ($0 * 20).rounded() / 20 }, in: 0.5...2, step: 0.05) { Text("Speed") }
                Text("\(tempo, format: .number.precision(.fractionLength(2)))×").monospacedDigit().fixedSize()
            }
        } header: {
            Text("Speed")
        } footer: {
            Text("The audio is kept with this speed, at the same pitch.")
        }
    }
}

/// A recording that would be replaced may be the only copy.
struct LosesRecording {
    let count: Int
    let replace: () -> Void
}

extension View {
    func asksToLoseRecording(_ losing: Binding<LosesRecording?>) -> some View {
        let count = losing.wrappedValue?.count ?? 1
        return alert(
            count == 1 ? "Replace your recording?" : "Replace \(count) of your recordings?", isPresented: .isSet(losing),
            presenting: losing.wrappedValue
        ) { losing in
            Button("Cancel", role: .cancel) {}
            Button(losing.count == 1 ? "Replace Recording" : "Replace Recordings", role: .destructive, action: losing.replace)
        } message: { _ in
            Text(count == 1 ? "It is deleted once the new audio is ready. Koro cannot bring it back." : "Each is deleted once its new audio is ready. Koro cannot bring them back.")
        }
    }
}

/// What becomes of the chosen file that the player waits for: how far it is, or what the user can do.
struct WaitingRecording: View {
    let held: PlayerModel.Held
    @Environment(LibraryModel.self) private var library

    var body: some View {
        if held.state == .waiting(.file) {
            if let entry = held.entry, let work = library.work {
                // Another entry must not show what this one had.
                AlignmentOfEntry(id: entry, work: work).id(entry)
            } else {
                NotAligned()
            }
        }
    }
}

private struct NotAligned: View {
    var body: some View { Text("Its recording is not aligned yet").font(.caption).foregroundStyle(.secondary) }
}

private struct AlignmentOfEntry: View {
    let id: String
    let work: WorkModel
    @Environment(LibraryModel.self) private var library
    @Environment(WindowModel.self) private var window
    @State private var audio: ChapterAudio?
    @State private var losing: LosesRecording?

    private struct Version: Equatable {
        let entries: Int
        let jobs: Int
    }

    var body: some View {
        VStack(spacing: 6) {
            if let audio {
                HStack {
                    if let job = audio.job {
                        JobLine(job: job, percent: work.percent(of: id), isAlignment: true)
                        Spacer(minLength: 0)
                        if case .failed = job { Button("Try Again") { change { [id] in try $0.retry(entry: id) } } }
                    } else {
                        NotAligned()
                        Spacer(minLength: 0)
                        Button("Align") { align(audio.entry) }.disabled(work.copying.contains(id))
                    }
                }
                .buttonStyle(.borderless)
                if case .noModel(let name) = audio.job, let models = library.models, models.facts.names.contains(name) {
                    ModelRow(name: name, models: models).font(.subheadline)
                }
            } else {
                // Until it is read, and when it cannot be.
                NotAligned().frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .frame(minHeight: 24)
        .task(id: Version(entries: library.entryRevision, jobs: work.revision)) { await load() }
        .asksToLoseRecording($losing)
    }

    private func load() async {
        let voice = library.player.voice
        await library.attempt(in: window) {
            do {
                audio = try await work.ask { [id] in try $0.entryAudio(entry: id, app: voice) }.audio
            } catch LibraryError.EntryDeleted {
                audio = nil
            }
        }
    }

    private func align(_ entry: Entry) {
        let agreed = entry.hasRecording ? [entry.audioHash].compactMap(\.self) : []
        let start = { change { [id] in _ = try $0.align(entries: [id], agreed: agreed) } }
        if agreed.isEmpty { start() } else { losing = LosesRecording(count: 1, replace: start) }
    }

    private func change(_ work: @escaping @Sendable (any KoroWorkProtocol) throws -> Void) { library.changeJobs(in: window, work) }
}
