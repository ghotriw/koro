import Foundation
import SwiftData

nonisolated extension Folder {
    /// The folder holds an imported book: it has a manifest. Protection of its structure follows this, whatever
    /// the folder's kind (decision 9 of docs/books-library.md).
    var hasImportedBook: Bool { bookManifest != nil }

    /// Adding, removing, reordering and moving single chapters are hidden. Renaming, the cover, continuous
    /// playback and deleting the whole folder stay.
    var protectsStructure: Bool { hasImportedBook }
}

nonisolated extension Entry {
    /// A chapter document is read-only everywhere: no editing, no copying of Markdown, no new text.
    var isReadOnly: Bool { contentKind == .document }

    /// The entry is a chapter of an imported book.
    var isInImportedBook: Bool { folder?.hasImportedBook == true }
}

/// The imported books of a library. Until sync and backup carry whole books (step 5 of docs/books-library.md) they
/// leave out every folder with an imported manifest and its entries, and a peer's or a backup's record never
/// touches them.
nonisolated struct BookExclusion {
    var folders: Set<UUID> = []
    var entries: Set<UUID> = []

    var isEmpty: Bool { folders.isEmpty }

    @MainActor
    init(in context: ModelContext) throws {
        for folder in try context.fetch(FetchDescriptor<Folder>()) where folder.hasImportedBook {
            folders.insert(folder.id)
            entries.formUnion(folder.entries.map(\.id))
        }
    }

    init(folders: Set<UUID> = [], entries: Set<UUID> = []) {
        self.folders = folders
        self.entries = entries
    }

    func excludes(folder id: UUID) -> Bool { folders.contains(id) }

    /// An entry of a book, or one that names a book as its folder.
    func excludes(entry id: UUID, folder folderID: UUID?) -> Bool {
        entries.contains(id) || (folderID.map(folders.contains) ?? false)
    }
}

nonisolated extension SyncManifest {
    /// The manifest without any record that belongs to a book, or names one.
    func withoutBooks(_ books: BookExclusion) -> SyncManifest {
        guard !books.isEmpty else { return self }
        var result = self
        result.folders = folders.filter { !books.excludes(folder: $0.id) }
        result.entries = entries.filter { !books.excludes(entry: $0.id, folder: $0.folderId) }
        result.notes = notes?.filter { !books.entries.contains($0.entryId) }
        result.tombstones = tombstones.filter { !books.folders.contains($0.id) && !books.entries.contains($0.id) }
        return result
    }
}
