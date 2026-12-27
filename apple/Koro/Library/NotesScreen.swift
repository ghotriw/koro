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
    @State private var sections: [Group]?
    @State private var edited: EntryNote?

    private nonisolated struct Group: Identifiable, Sendable {
        let id: String
        /// None when the entry of these notes is not here.
        let entry: Entry?
        /// The book it is a chapter of.
        let book: Folder?
        let notes: [EntryNote]
    }

    var body: some View {
        ScrollViewReader { scroll in
            List {
                ForEach(sections ?? []) { section in
                    Section {
                        ForEach(section.notes) { row($0, of: section.entry) }
                    } header: {
                        if let title = title(of: section) { Text(title) }
                    }
                }
            }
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
        .task(id: [library.noteRevision, library.entryRevision]) { await load() }
        .sheet(item: $edited) { CommentEditor(note: $0) }
    }

    private func title(of section: Group) -> String? {
        let title = section.entry?.title ?? "Without Entry"
        switch scope {
        case .entry: return nil
        case .book: return title
        case .all: return section.book.map { "\($0.name) — \(title)" } ?? title
        }
    }

    private func load() async {
        await library.attempt(in: window) {
            sections = try await library.ask { [scope] core in
                let notes =
                    switch scope {
                    case .entry(let id): try core.notes(entry: id)
                    case .book(let id, _): try core.folderNotes(folder: id)
                    case .all: try core.allNotes()
                    }
                return try Self.sections(of: notes, core)
            }
        }
    }

    private nonisolated static func sections(of notes: [EntryNote], _ core: any KoroLibraryProtocol) throws -> [Group] {
        // Each group is in the order of its text already.
        let byEntry = Dictionary(grouping: notes, by: \.entry)
        let folders = Dictionary(uniqueKeysWithValues: try core.folders().map { ($0.id, $0) })
        /// What is shown together: a book, or one entry.
        struct Whole {
            var groups: [Group]
            var latest: Int64 { groups.flatMap(\.notes).map(\.createdAt).max() ?? 0 }
        }
        var wholes: [Whole] = []
        var books: Set<String> = []
        for (id, notes) in byEntry {
            var entry: Entry?
            do { entry = try core.entry(id: id) } catch LibraryError.EntryDeleted {}
            guard let entry, let book = folders[entry.folder], book.kind == .book else {
                wholes.append(Whole(groups: [Group(id: id, entry: entry, book: nil, notes: notes)]))
                continue
            }
            guard books.insert(book.id).inserted else { continue }
            let chapters = try core.entries(folder: book.id)
            wholes.append(
                Whole(groups: chapters.compactMap { chapter in
                    byEntry[chapter.id].map { Group(id: chapter.id, entry: chapter, book: book, notes: $0) }
                }))
        }
        // The book or entry the user made a note in last comes first.
        return wholes.sorted { $0.latest > $1.latest }.flatMap(\.groups)
    }

    private var all: String {
        (sections ?? []).map { section in
            ([title(of: section)].compactMap { $0 } + section.notes.map(\.copied)).joined(separator: "\n\n")
        }
        .joined(separator: "\n\n\n")
    }

    private func row(_ note: EntryNote, of entry: Entry?) -> some View {
        Button {
            guard let entry else { return }
            let isInBook = library.folder(entry.folder)?.kind == .book
            // Without a place: the chapter of a book, and an entry where the user left it.
            let place = note.range.map { Opening.Place.offset(entry: entry.id, $0.start) }
                ?? (isInBook ? .chapter(entry.id) : .saved)
            open(.entry(entry, in: library.folder(entry.folder), at: place))
        } label: {
            NoteRow(note: note)
        }
        .buttonStyle(.plain)
        .disabled(entry == nil)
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
            Button("Copy", systemImage: "doc.on.doc") { Clipboard.copy(note.copied) }.tint(.blue)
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
    @State private var asksToReplace = false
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
            .confirmationDialog("The comment was changed elsewhere", isPresented: $asksToReplace, titleVisibility: .visible) {
                Button("Replace It with Mine", role: .destructive) { save(replacing: true) }
                Button("Keep Editing", role: .cancel) {}
            }
            .confirmationDialog("This note was deleted", isPresented: $isDeleted, titleVisibility: .visible) {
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

    private func save(replacing: Bool = false) {
        let comment = text.trimmingCharacters(in: .whitespacesAndNewlines)
        isSaving = true
        Task {
            defer { isSaving = false }
            do {
                try await library.inOrder { [note, started] core in
                    let from = try replacing ? core.notes(entry: note.entry).first { $0.id == note.id }?.comment : started
                    try core.setComment(id: note.id, comment: TextChange(from: from ?? started, to: comment))
                }
                dismiss()
            } catch LibraryError.ChangedMeanwhile {
                asksToReplace = true
            } catch LibraryError.NoteDeleted {
                isDeleted = true
            } catch {
                self.error = error.text
            }
        }
    }
}
