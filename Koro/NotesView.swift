import KoroLibrary
import SwiftData
import SwiftUI

#if os(iOS)
    import UIKit
#endif

/// Lists saved notes. With an `entry` it shows that entry's notes in text order (presented as a
/// sheet from `ReaderView`); without one it shows every note grouped by entry (pushed from `LibraryView`).
struct NotesView: View {
    @Environment(\.modelContext) private var modelContext
    @Environment(\.dismiss) private var dismiss

    private let entry: Entry?
    /// Per-entry mode: called when a note is tapped (the reader goes to it).
    private let onSelect: ((Note) -> Void)?
    /// Per-entry mode: whether a tap on the note can do anything (the reader can go to it).
    private let canSelect: ((Note) -> Bool)?

    @Query private var notes: [Note]
    @Query private var entries: [Entry]

    @State private var noteToEdit: Note?
    @State private var destination: NoteDestination?
    @State private var toast: ToastMessage?
    @State private var deleteError: String?

    init(entry: Entry? = nil, canSelect: ((Note) -> Bool)? = nil, onSelect: ((Note) -> Void)? = nil) {
        self.entry = entry
        self.canSelect = canSelect
        self.onSelect = onSelect
        if let entry {
            let entryId = entry.id
            _notes = Query(filter: #Predicate<Note> { $0.entryId == entryId }, sort: \Note.createdAt)
        } else {
            _notes = Query(sort: \Note.createdAt, order: .reverse)
        }
    }

    private struct NoteDestination: Identifiable, Hashable {
        let id: UUID
        let entry: Entry
        let range: NSRange?
    }

    private struct NoteGroup: Identifiable {
        /// nil for the group of notes whose entry doesn't exist locally.
        let entry: Entry?
        let notes: [Note]
        var id: String { entry?.id.uuidString ?? "orphans" }
        var title: String { entry?.title ?? "Without Entry" }
    }

    /// Notes of one entry in reading order; unanchored notes (quote no longer in the text) go last.
    private func inTextOrder(_ notes: [Note]) -> [Note] {
        notes.sorted { a, b in
            if a.rangeLocation != b.rangeLocation { return a.rangeLocation < b.rangeLocation }
            return a.createdAt < b.createdAt
        }
    }

    /// Global mode: one section per entry, most recently annotated entry first. Notes whose entry
    /// doesn't exist locally (e.g. a sync that stopped mid-transfer) go in a last "Without Entry"
    /// section, so they can still be copied or deleted.
    private var sections: [NoteGroup] {
        let entryMap = Dictionary(uniqueKeysWithValues: entries.map { ($0.id, $0) })
        var order: [UUID] = []
        var grouped: [UUID: [Note]] = [:]
        var orphans: [Note] = []
        for note in notes {  // `notes` is newest first
            guard entryMap[note.entryId] != nil else {
                orphans.append(note)
                continue
            }
            if grouped[note.entryId] == nil { order.append(note.entryId) }
            grouped[note.entryId, default: []].append(note)
        }
        var result = order.map { NoteGroup(entry: entryMap[$0]!, notes: inTextOrder(grouped[$0]!)) }
        if !orphans.isEmpty {
            result.append(NoteGroup(entry: nil, notes: orphans))
        }
        return result
    }

    var body: some View {
        content
            .navigationTitle("Notes")
            .inlineTitle()
            .toolbar {
                if entry != nil {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Done") { dismiss() }
                    }
                }
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        copy(allNotesText, message: "All notes copied")
                    } label: {
                        Label("Copy All", systemImage: "doc.on.doc")
                    }
                    .disabled(isEmpty)
                }
            }
            .sheet(item: $noteToEdit) { note in
                NavigationStack {
                    NoteCommentEditor(note: note)
                }
                .presentationDetents([.medium, .large])
            }
            .navigationDestination(item: $destination) { dest in
                ReaderView(entry: dest.entry, startRange: dest.range)
            }
            .toast($toast)
            .alert(
                "Couldn’t Delete the Note",
                isPresented: Binding(get: { deleteError != nil }, set: { if !$0 { deleteError = nil } })
            ) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(deleteError ?? "")
            }
    }

    private var isEmpty: Bool {
        entry != nil ? notes.isEmpty : sections.isEmpty
    }

    @ViewBuilder
    private var content: some View {
        if isEmpty {
            ContentUnavailableView(
                "No Notes",
                systemImage: "note.text",
                description: Text("Select text in the reader and choose “Add to Notes”.")
            )
        } else if entry != nil {
            List {
                ForEach(inTextOrder(notes)) { note in
                    row(for: note)
                }
            }
        } else {
            List {
                ForEach(sections) { section in
                    Section(section.title) {
                        ForEach(section.notes) { note in
                            row(for: note)
                        }
                    }
                }
            }
        }
    }

    private func row(for note: Note) -> some View {
        openingRow(for: note)
            .contextMenu {
                Button {
                    copy(note.quote, message: "Copied")
                } label: {
                    Label("Copy", systemImage: "doc.on.doc")
                }
                if !note.comment.isEmpty {
                    Button {
                        copy(note.clipboardText, message: "Copied")
                    } label: {
                        Label("Copy with Comment", systemImage: "doc.on.doc.fill")
                    }
                }
                Button {
                    noteToEdit = note
                } label: {
                    Label(note.comment.isEmpty ? "Add Comment" : "Edit Comment", systemImage: "square.and.pencil")
                }
                Divider()
                Button(role: .destructive) {
                    delete(note)
                } label: {
                    Label("Delete", systemImage: "trash")
                }
            }
            .swipeActions(edge: .trailing) {
                Button(role: .destructive) {
                    delete(note)
                } label: {
                    Label("Delete", systemImage: "trash")
                }
            }
            .swipeActions(edge: .leading) {
                Button {
                    copy(note.clipboardText, message: "Copied")
                } label: {
                    Label("Copy", systemImage: "doc.on.doc")
                }
                .tint(.blue)
            }
    }

    /// A button only where a tap does something.
    @ViewBuilder
    private func openingRow(for note: Note) -> some View {
        if canOpen(note) {
            Button {
                open(note)
            } label: {
                NoteRow(note: note)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        } else {
            NoteRow(note: note)
        }
    }

    // MARK: - Actions

    /// In the reader's sheet a tap goes to the quote, which must still be in the text. With audio it also
    /// seeks there, so the quote needs a spoken word.
    /// Otherwise the tap is ignored (rather than closing the sheet with nothing happening).
    /// The global screen opens the entry if it exists locally.
    private func canOpen(_ note: Note) -> Bool {
        guard onSelect != nil else { return entries.contains { $0.id == note.entryId } }
        return canSelect?(note) ?? false
    }

    private func open(_ note: Note) {
        if let onSelect {
            onSelect(note)
            dismiss()
        } else if let target = entries.first(where: { $0.id == note.entryId }) {
            destination = NoteDestination(id: note.id, entry: target, range: note.range)
        }
    }

    private func delete(_ note: Note) {
        // A sync deleted it while the menu was open.
        guard note.modelContext != nil else { return }
        do {
            try DeletionService.delete(note, in: modelContext)
        } catch {
            deleteError = error.localizedDescription
        }
    }

    private var allNotesText: String {
        if entry != nil {
            return inTextOrder(notes).map(\.clipboardText).joined(separator: "\n\n")
        }
        return sections.map { section in
            ([section.title] + section.notes.map(\.clipboardText)).joined(separator: "\n\n")
        }
        .joined(separator: "\n\n\n")
    }

    private func copy(_ text: String, message: String) {
        Clipboard.copy(text)
        #if os(iOS)
            UINotificationFeedbackGenerator().notificationOccurred(.success)
        #endif
        toast = ToastMessage(message)
    }
}

// MARK: - Row

private struct NoteRow: View {
    let note: Note

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(note.quote)
                .font(.body)
                .lineLimit(8)
                .padding(.leading, 10)
                .overlay(alignment: .leading) {
                    Capsule()
                        .fill(Color.accentColor.opacity(0.6))
                        .frame(width: 3)
                }

            if !note.comment.isEmpty {
                Text(note.comment)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }

            if note.range == nil {
                Label("No longer in the text", systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
        }
        .padding(.vertical, 4)
    }
}

// MARK: - Comment editor

struct NoteCommentEditor: View {
    @Environment(\.modelContext) private var modelContext
    @Environment(\.dismiss) private var dismiss
    let note: Note
    @State private var text: String
    /// What the user started from: a sync may bring another comment meanwhile.
    @State private var started: String
    @State private var saveError: String?
    @State private var confirmsDiscarding = false
    private var hasChanges: Bool { text != started }

    init(note: Note) {
        self.note = note
        _started = State(initialValue: note.comment)
        _text = State(initialValue: note.comment)
    }

    var body: some View {
        Form {
            Section("Quote") {
                Text(note.quote)
                    .foregroundStyle(.secondary)
                    .lineLimit(6)
            }
            Section("Comment") {
                TextEditor(text: $text)
                    .frame(minHeight: 120)
            }
        }
        #if os(macOS)
            .formStyle(.grouped)
            .frame(width: 460, height: 300)
        #endif
        .keepsInLibrary([note.id, note.entryId])
        .navigationTitle("Comment")
        .inlineTitle()
        .asksBeforeDiscarding(hasChanges, isAsking: $confirmsDiscarding) { dismiss() }
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Cancel") { if hasChanges { confirmsDiscarding = true } else { dismiss() } }
            }
            ToolbarItem(placement: .confirmationAction) {
                Button("Save", action: save)
            }
        }
        .alert(
            "Couldn’t Save the Comment",
            isPresented: Binding(get: { saveError != nil }, set: { if !$0 { saveError = nil } })
        ) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(saveError ?? "")
        }
    }

    /// When it cannot be saved, the editor stays open with what the user wrote.
    private func save() {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            if trimmed != started { try LibraryCommands.setComment(trimmed, of: note, in: modelContext) }
            dismiss()
        } catch {
            saveError = error.localizedDescription
        }
    }
}

// MARK: - Toast

/// A transient message. Each instance is unique, so showing the same text twice restarts the timer.
struct ToastMessage: Equatable {
    let id = UUID()
    let text: String
    init(_ text: String) { self.text = text }
}

/// Shows the message and calls `onEnd`, animated, when its time is over.
struct ToastText: View {
    let message: ToastMessage
    let onEnd: () -> Void

    var body: some View {
        Text(message.text)
            .font(.subheadline.weight(.medium))
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .glassEffect(in: Capsule())
            .task(id: message) {
                // Cancelled when another message takes its place: that one has its own time.
                guard (try? await Task.sleep(for: .seconds(1.5))) != nil else { return }
                withAnimation { onEnd() }
            }
    }
}

private struct ToastModifier: ViewModifier {
    @Binding var message: ToastMessage?

    func body(content: Content) -> some View {
        content.overlay(alignment: .bottom) {
            if let message {
                ToastText(message: message) { self.message = nil }
                    .padding(.bottom, 24)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.spring(duration: 0.3), value: message)
    }
}

extension View {
    /// Shows `message` briefly at the bottom of the view, then clears it.
    func toast(_ message: Binding<ToastMessage?>) -> some View {
        modifier(ToastModifier(message: message))
    }
}
