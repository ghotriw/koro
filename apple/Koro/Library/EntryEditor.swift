import KoroBindings
import SwiftUI

/// The title and the Markdown of an entry.
struct EntryEditor: View {
    enum Subject: Identifiable {
        case new(folder: String)
        case entry(Entry, EntryForEditing)

        var id: String {
            switch self {
            case .new: "new"
            case .entry(let entry, _): entry.id
            }
        }
    }

    let subject: Subject
    @Environment(LibraryModel.self) private var library
    @Environment(WindowModel.self) private var window
    @Environment(\.dismiss) private var dismiss
    @State private var title: String
    @State private var text: String
    @State private var isSaving = false
    @State private var asksToDiscard = false
    @State private var recordingToDelete: String?
    @State private var error: String?
    /// Of a new entry, to be aligned with its text.
    @State private var recording: URL?
    @State private var tempo = 1.0
    @State private var isPicking = false
    /// What the user started from.
    @State private var started: (title: String, text: String)
    /// What the entry is now, when it was changed elsewhere meanwhile.
    @State private var other: Other?
    /// The entry, or the folder of a new one, was deleted elsewhere meanwhile.
    @State private var isDeleted = false

    private nonisolated struct Other: Sendable {
        var title: String
        var text: String
    }

    init(subject: Subject) {
        self.subject = subject
        let started = if case .entry(_, let now) = subject { (now.title, now.markdown) } else { ("", "") }
        _started = State(initialValue: started)
        _title = State(initialValue: started.0)
        _text = State(initialValue: started.1)
    }

    private var hasChanges: Bool { (title, text) != started || recording != nil }

    var body: some View {
        NavigationStack {
            Form {
                Section { TextField("Title", text: $title) }
                Section("Text, with Markdown") { TextEditor(text: $text).frame(minHeight: 260) }
                if isNew, library.work != nil {
                    Section {
                        if let recording {
                            LabeledContent("File", value: recording.lastPathComponent)
                            Button("Remove the File") { self.recording = nil }
                        } else {
                            Button("Align with Audio File…") { isPicking = true }
                        }
                    } header: {
                        Text("Your Recording")
                    } footer: {
                        Text("A recording that reads this text. Without one the text is spoken.")
                    }
                    if recording != nil { TempoSection(tempo: $tempo) }
                }
            }
            .koroControls()
            // What is written now would not be saved, and lost when the editor closes.
            .disabled(isSaving)
            .editorSize(width: 620, height: 560)
            .navigationTitle(isNew ? "New Entry" : "Edit Entry")
            .inlineTitle()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { if hasChanges { asksToDiscard = true } else { dismiss() } }.disabled(isSaving)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { save() }.disabled(isSaving || title.isBlank || text.isBlank)
                }
            }
            .fileImporter(isPresented: $isPicking, allowedContentTypes: [.audio]) { result in
                switch result {
                case .success(let file):
                    recording = file
                    if title.isBlank { title = file.deletingPathExtension().lastPathComponent }
                case .failure(let error): self.error = error.localizedDescription
                }
            }
            .discardQuestion($asksToDiscard, hasChanges: hasChanges) { dismiss() }
            .confirmationDialog("Delete the recording?", isPresented: .isSet($recordingToDelete), titleVisibility: .visible, presenting: recordingToDelete) { hash in
                Button("Save and Delete the Recording", role: .destructive) { save(agreed: hash) }
            } message: { _ in
                Text("Nothing in the new text matches the recording of this entry.")
            }
            .confirmationDialog(
                "This entry was changed elsewhere", isPresented: .isSet($other), titleVisibility: .visible, presenting: other
            ) { other in
                Button("Replace It with Mine", role: .destructive) {
                    // What the user left alone is taken as it is now.
                    if title == started.title { title = other.title }
                    if text == started.text { text = other.text }
                    started = (other.title, other.text)
                    save()
                }
                Button("Take the Other One") {
                    guard Clipboard.copy(written) else { return error = Clipboard.failure }
                    (title, text) = (other.title, other.text)
                    started = (other.title, other.text)
                }
                Button("Keep Editing", role: .cancel) {}
            } message: { _ in
                Text("Another window or device saved it while you were writing. If you take the other one, your title and text are copied.")
            }
            .confirmationDialog(
                isNew ? "This folder was deleted" : "This entry was deleted", isPresented: $isDeleted, titleVisibility: .visible
            ) {
                if case .entry(let entry, _) = subject, library.folder(entry.folder) != nil {
                    Button("Save as a New Entry") { save(asNewIn: entry.folder) }
                }
                Button("Copy the Text and Close") {
                    guard Clipboard.copy(written) else { return error = Clipboard.failure }
                    dismiss()
                }
                Button("Keep Editing", role: .cancel) {}
            } message: {
                Text("It was deleted in another window or on another device while you were writing.")
            }
            .alert("The entry was not saved", isPresented: .isSet($error), presenting: error) { _ in
            } message: {
                Text($0)
            }
        }
    }

    /// All of it: nothing else has it any more.
    private var written: String { title.isBlank ? text : "\(title)\n\n\(text)" }

    private var isNew: Bool { if case .new = subject { true } else { false } }

    /// When it fails, the editor stays open with what the user wrote. `folder` gets it as a new entry.
    private func save(agreed: String? = nil, asNewIn folder: String? = nil) {
        isSaving = true
        let (trimmed, text) = (title.trimmingCharacters(in: .whitespacesAndNewlines), text)
        // Only what the user changed: the rest may have changed elsewhere meanwhile.
        let newTitle = title == started.title ? nil : TextChange(from: started.title, to: trimmed)
        let newText = text == started.text ? nil : TextChange(from: started.text, to: text)
        let subject = folder.map { .new(folder: $0) } ?? subject
        Task {
            defer { isSaving = false }
            do {
                let new = try await library.inOrder { core -> String? in
                    switch subject {
                    case .new(let folder): return try core.addEntry(folder: folder, title: trimmed, markdown: text)
                    case .entry(let entry, _):
                        try core.editEntry(
                            id: entry.id, title: newTitle, markdown: newText, agreed: agreed)
                        return nil
                    }
                }
                if let new, let recording { await align(new, with: recording) }
                dismiss()
            } catch LibraryError.ChangedMeanwhile {
                await findOther()
            } catch LibraryError.RecordingWouldBeLost(let hash) {
                recordingToDelete = hash
            } catch LibraryError.EntryDeleted, LibraryError.FolderDeleted {
                isDeleted = true
            } catch {
                self.error = error.text
            }
        }
    }

    /// The entry is there already, and stays without its recording when that cannot be had.
    private func align(_ entry: String, with recording: URL) async {
        do {
            try await library.chooseRecording(recording, for: entry, tempo: tempo)
            library.changeJobs(in: window) { _ = try $0.align(entries: [entry], agreed: []) }
        } catch {
            library.show("The entry is saved without its recording. \(error.text)", in: window)
        }
    }

    private func findOther() async {
        guard case .entry(let entry, _) = subject else { return }
        do {
            other = try await library.ask { core in
                let now = try core.entryForEditing(id: entry.id)
                return Other(title: now.title, text: now.markdown)
            }
        } catch LibraryError.EntryDeleted {
            isDeleted = true
        } catch {
            self.error = error.text
        }
    }
}

extension String {
    var isBlank: Bool { allSatisfy(\.isWhitespace) }
}

extension View {
    /// Of an editor in a sheet: a swipe does not close it while it has changes, nor does a deletion made elsewhere, and `asks`
    /// asks whether to give them up.
    func discardQuestion(_ asks: Binding<Bool>, hasChanges: Bool, discard: @escaping () -> Void) -> some View {
        modifier(KeepsWhatIsWritten(hasChanges: hasChanges))
            .confirmationDialog("Discard your changes?", isPresented: asks, titleVisibility: .visible) {
                Button("Discard Changes", role: .destructive, action: discard)
                Button("Keep Editing", role: .cancel) {}
            }
    }
}

private struct KeepsWhatIsWritten: ViewModifier {
    let hasChanges: Bool
    @Environment(WindowModel.self) private var window

    func body(content: Content) -> some View {
        content
            .interactiveDismissDisabled(hasChanges)
            .onChange(of: hasChanges, initial: true) { window.isWriting = hasChanges }
            .onDisappear { window.isWriting = false }
    }
}
