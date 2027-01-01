import KoroBindings
import SwiftUI

/// The notes of one entry, of a whole book, or of the library. Those of a book are under its chapters, in reading order: a
/// note is kept with its chapter, but to the user it is one of the book.
struct NotesScreen: View {
    enum Scope: Hashable {
        case entry(String)
        /// The folder of a book, and the chapter that is read now.
        case book(String, current: String?)
        case all
    }

    let scope: Scope
    let open: (Opening) -> Void

    @Environment(LibraryModel.self) private var library
    @Environment(WindowModel.self) private var window
    @State private var sections: [NoteSection]?
    @State private var edited: EntryNote?

    private var isFullScreen: Bool {
        if case .all = scope { return true }
        return false
    }

    var body: some View {
        ScrollViewReader { scroll in
            List {
                ForEach(sections ?? [], id: \.id) { section in
                    Section {
                        ForEach(section.notes) { row($0, of: section) }.koroRow(isFullScreen)
                    } header: {
                        if let title = title(of: section) { Text(title) }
                    }
                }
            }
            .koroControls()
            .koroPage(isFullScreen)
            .onChange(of: sections == nil) {
                guard case .book(_, let current?) = scope else { return }
                scroll.scrollTo(sections?.first { $0.id == current }?.notes.first?.id, anchor: .top)
            }
        }
        .overlay {
            if sections?.isEmpty == true {
                ContentUnavailableView(
                    "No Notes", systemImage: "note.text",
                    description: Text("Select text in the reader and choose “Add to Notes”."))
            }
        }
        .navigationTitle("Notes")
        .inlineTitle()
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button("Copy All", systemImage: "doc.on.doc") { Clipboard.copy(all) }.disabled(sections?.isEmpty != false)
            }
        }
        .task(id: [asked, library.noteRevision, library.entryRevision] as [AnyHashable]) { await load() }
        .sheet(item: $edited) { CommentEditor(note: $0) }
    }

    private func title(of section: NoteSection) -> String? {
        // A note from another device can come before its entry.
        let title = section.entry?.title ?? "Without Entry"
        switch scope {
        case .entry: return nil
        case .book: return title
        case .all: return section.book.map { "\($0) — \(title)" } ?? title
        }
    }

    private var asked: KoroBindings.NotesScope {
        switch scope {
        case .entry(let id): .entry(id)
        case .book(let id, _): .book(id)
        case .all: .all
        }
    }

    private func load() async {
        await library.attempt(in: window) { sections = try await library.ask { [asked] in try $0.notes(scope: asked) } }
    }

    private var all: String {
        (sections ?? []).map { section in
            ([title(of: section)].compactMap { $0 } + section.notes.map(\.copied)).joined(separator: "\n\n")
        }
        .joined(separator: "\n\n\n")
    }

    private func row(_ note: EntryNote, of section: NoteSection) -> some View {
        Button {
            guard let entry = section.entry else { return }
            // Without a place: the chapter of a book, and an entry where the user left it.
            let place = note.range.map { Opening.Place.offset(entry: entry.id, $0.start, in: note.text) }
                ?? (section.book != nil ? .chapter(entry.id) : .saved)
            open(.entry(entry, at: place))
        } label: {
            NoteRow(note: note)
        }
        .buttonStyle(.plain)
        .disabled(section.entry == nil)
        .contextMenu {
            Button("Copy", systemImage: "doc.on.doc") { Clipboard.copy(note.copied) }
            Button(note.comment.isEmpty ? "Add Comment" : "Edit Comment", systemImage: "square.and.pencil") { edited = note }
            Divider()
            Button("Delete", systemImage: "trash", role: .destructive) { delete(note) }
        }
        .swipeActions {
            Button("Delete", systemImage: "trash", role: .destructive) { delete(note) }
            Button("Comment", systemImage: "square.and.pencil") { edited = note }.tint(.orange)
        }
        .swipeActions(edge: .leading) {
            Button("Copy", systemImage: "doc.on.doc") { Clipboard.copy(note.copied) }.tint(.koroAccent)
        }
    }

    private func delete(_ note: EntryNote) { library.change(in: window) { try $0.deleteNote(id: note.id) } }
}

extension EntryNote {
    /// The quote, followed by the comment if there is one.
    var copied: String { comment.isEmpty ? quote : "\(quote)\n\n\(comment)" }
}

private struct NoteRow: View {
    let note: EntryNote

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(note.quote)
                .lineLimit(8)
                .padding(.leading, 10)
                .overlay(alignment: .leading) { Capsule().fill(.tint.opacity(0.6)).frame(width: 3) }
            if !note.comment.isEmpty { Text(note.comment).font(.subheadline).foregroundStyle(.secondary) }
            if note.range == nil {
                Label("No longer in the text", systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.orange)
            }
        }
        .padding(.vertical, 4)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(.rect)
    }
}

private struct CommentEditor: View {
    let note: EntryNote
    @Environment(LibraryModel.self) private var library
    @Environment(\.dismiss) private var dismiss
    @State private var text: String
    @State private var asksToDiscard = false
    /// The comment there is now, when it was changed elsewhere meanwhile.
    @State private var other: String?
    @State private var isSaving = false
    /// What the user started from.
    @State private var started: String
    @State private var error: String?
    /// The note was deleted elsewhere meanwhile.
    @State private var isDeleted = false

    init(note: EntryNote) {
        self.note = note
        _text = State(initialValue: note.comment)
        _started = State(initialValue: note.comment)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Quote") { Text(note.quote).foregroundStyle(.secondary).lineLimit(6) }
                Section("Comment") { TextEditor(text: $text).frame(minHeight: 120) }
            }
            .koroControls()
            .disabled(isSaving)
            .editorSize(height: 340)
            .navigationTitle("Comment")
            .inlineTitle()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { if text != started { asksToDiscard = true } else { dismiss() } }.disabled(isSaving)
                }
                ToolbarItem(placement: .confirmationAction) { Button("Save") { save() }.disabled(isSaving) }
            }
            .discardQuestion($asksToDiscard, hasChanges: text != started) { dismiss() }
            .alert("The comment was changed elsewhere", isPresented: .isSet($other), presenting: other) { other in
                Button("Replace It with Mine", role: .destructive) { save(over: other) }
                Button("Keep Editing", role: .cancel) {}
            } message: {
                Text("It is now:\n\n\($0.isEmpty ? String(localized: "(empty)") : $0)")
            }
            .alert("This note was deleted", isPresented: $isDeleted) {
                Button("Copy the Comment and Close") {
                    guard Clipboard.copy(text) else { return error = Clipboard.failure }
                    dismiss()
                }
                Button("Keep Editing", role: .cancel) {}
            } message: {
                Text("It was deleted in another window or on another device while you were writing.")
            }
            .alert("The comment was not saved", isPresented: .isSet($error), presenting: error) { _ in
            } message: {
                Text($0)
            }
        }
    }

    private func save(over agreed: String? = nil) {
        let comment = text.trimmingCharacters(in: .whitespacesAndNewlines)
        isSaving = true
        Task {
            defer { isSaving = false }
            do {
                try await library.inOrder { [note, started] core in
                    try core.setComment(id: note.id, comment: TextChange(from: agreed ?? started, to: comment))
                }
                dismiss()
            } catch LibraryError.ChangedMeanwhile {
                await askToReplace()
            } catch LibraryError.NoteDeleted {
                isDeleted = true
            } catch {
                self.error = error.text
            }
        }
    }

    /// Only what the user is shown is replaced.
    private func askToReplace() async {
        do {
            let notes = try await library.ask { [note] in try $0.notes(scope: .entry(note.entry)).flatMap(\.notes) }
            if let now = notes.first(where: { $0.id == note.id }) { other = now.comment } else { isDeleted = true }
        } catch {
            self.error = error.text
        }
    }
}
