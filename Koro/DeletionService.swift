import Foundation
import SwiftData

/// Central deletion utility. Always use this instead of calling modelContext.delete directly.
/// Ensures files are cleaned up and tombstones are written (when sync is active).
enum DeletionService {

    // MARK: - Public API

    /// Deletes a folder. A book's files go only after the deletion is saved: a save that fails, or a kill before
    /// it, leaves the book with its files, and the error is thrown. An ordinary folder is only marked in the
    /// context, as before.
    static func delete(
        _ folder: Folder, in context: ModelContext, books: BookStorage = BookStorage(),
        save: (ModelContext) throws -> Void = { try $0.save() }
    ) throws {
        guard folder.hasImportedBook else {
            // Write tombstones for all child entries first (cascade won't do it for us)
            for entry in folder.entries {
                writeEntryTombstone(entry, in: context)
                removeEntryFiles(entry)
                deleteNotes(ofEntry: entry.id, in: context)
            }
            writeFolderTombstone(folder, in: context)
            if let imageName = folder.coverImageName {
                CoverImageManager.shared.deleteImage(named: imageName)
            }
            context.delete(folder)
            return
        }

        // A book never syncs yet (step 5), so no peer has anything to delete: no tombstones for it. What it owns on
        // disk is collected now and removed after the save.
        let id = folder.id
        let coverName = folder.coverImageName
        let afterSave = folder.entries.map { entryFileRemoval($0) }
        // Everything the deletion cascades to is loaded first: a rollback of unloaded objects traps in SwiftData.
        _ = folder.bookManifest?.contents
        for entry in folder.entries {
            _ = entry.content?.tokens
            deleteNotes(ofEntry: entry.id, in: context)
        }
        context.delete(folder)
        do {
            try save(context)
        } catch {
            // Nothing of the deletion may stay pending: a later save or an autosave would finish it and the
            // files would never be removed.
            context.rollback()
            throw error
        }
        afterSave.forEach { $0() }
        books.removeFiles(of: id)
        if let coverName { CoverImageManager.shared.deleteImage(named: coverName) }
    }

    static func delete(_ entry: Entry, in context: ModelContext) {
        writeEntryTombstone(entry, in: context)
        removeEntryFiles(entry)
        deleteNotes(ofEntry: entry.id, in: context)
        context.delete(entry)
    }

    static func delete(_ note: Note, in context: ModelContext) {
        writeNoteTombstone(note, in: context)
        context.delete(note)
    }

    /// Notes are linked by `entryId`, not a relationship, so the entry's cascade doesn't reach them.
    /// No note tombstones here: the entry's tombstone covers them (sync never inserts notes of a
    /// tombstoned entry), and if the entry is resurrected by sync its notes come back with it.
    private static func deleteNotes(ofEntry entryId: UUID, in context: ModelContext) {
        let descriptor = FetchDescriptor<Note>(predicate: #Predicate { $0.entryId == entryId })
        for note in (try? context.fetch(descriptor)) ?? [] {
            context.delete(note)
        }
    }

    // MARK: - Private helpers

    private static var hasEverPaired: Bool {
        UserDefaults.standard.bool(forKey: "koro.hasEverPaired")
    }

    private static func writeFolderTombstone(_ folder: Folder, in context: ModelContext) {
        guard hasEverPaired else { return }
        let tombstone = Tombstone(
            id: folder.id,
            entityType: "folder",
            deletedAt: .now,
            version: folder.version + 1
        )
        context.insert(tombstone)
    }

    private static func writeEntryTombstone(_ entry: Entry, in context: ModelContext) {
        guard hasEverPaired else { return }
        let tombstone = Tombstone(
            id: entry.id,
            entityType: "entry",
            deletedAt: .now,
            version: entry.version + 1
        )
        context.insert(tombstone)
    }

    private static func writeNoteTombstone(_ note: Note, in context: ModelContext) {
        guard hasEverPaired else { return }
        let tombstone = Tombstone(
            id: note.id,
            entityType: "note",
            deletedAt: .now,
            version: note.version + 1
        )
        context.insert(tombstone)
    }

    private static func removeEntryFiles(_ entry: Entry) {
        entryFileRemoval(entry)()
    }

    /// What removing the entry's audio does, captured now so it can run after the entry is gone.
    private static func entryFileRemoval(_ entry: Entry) -> () -> Void {
        let id = entry.id
        let name = entry.audioFileURL?.lastPathComponent
        return {
            let fm = FileManager.default
            let docs = fm.urls(for: .documentDirectory, in: .userDomainMask)[0]
            AudioLibrary.supersede(id)
            if let name { try? fm.removeItem(at: docs.appendingPathComponent(name)) }
        }
    }
}
