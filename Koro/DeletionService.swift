import Foundation
import SwiftData

/// Central deletion utility. Always use this instead of calling modelContext.delete directly.
/// Ensures files are cleaned up and tombstones are written. They are written whether or not the device syncs and are
/// kept for good: a device that was away, or its old manifest, would otherwise bring back what was deleted.
enum DeletionService {

    // MARK: - Public API

    /// Deletes a folder. A book is deleted and saved at once, and its files (resources and source file) go only
    /// after the save: a save that fails, or a kill before it, leaves the book with its files, and the error is
    /// thrown. An ordinary folder is only marked in the context, as before.
    ///
    /// A book's save is the context's only one in progress: whatever was pending is saved first, so a failure
    /// rolls back this deletion and nothing else. Without that, `context.rollback()` below would discard other
    /// unsaved changes (a sync's merge holds tombstones and records pending).
    /// - Parameter tombstones: false when the deletion comes from another device: the sync takes its tombstones as they
    ///   are. One written here would be of a higher version and win over an edit the deletion must lose to.
    /// - Parameter discard: gets the files of a folder that is not a book, which go before the caller saves.
    static func delete(
        _ folder: Folder, in context: ModelContext, books: BookStorage = BookStorage(), tombstones: Bool = true,
        discard: (URL) -> Void = { try? FileManager.default.removeItem(at: $0) },
        save: (ModelContext) throws -> Void = { try $0.save() }
    ) throws {
        guard folder.hasImportedBook else {
            // Write tombstones for all child entries first (cascade won't do it for us)
            for entry in folder.entries {
                if tombstones { writeEntryTombstone(entry, in: context) }
                removeEntryFiles(entry, discard)
                deleteNotes(ofEntry: entry.id, in: context)
                AudioQueue.forget(entryID: entry.id, in: context, discard: discard)
            }
            if tombstones { writeFolderTombstone(folder, in: context) }
            if let cover = CoverImageManager.shared.getURL(for: folder.coverImageName) { discard(cover) }
            context.delete(folder)
            return
        }

        // Nothing of the deletion is touched when this fails.
        try save(context)

        // What the book owns on disk is collected now and removed after the save.
        let id = folder.id
        let coverName = folder.coverImageName
        var afterSave = folder.entries.map { entryFileRemoval($0) }
        // Everything the deletion cascades to is loaded first: a rollback of unloaded objects traps in SwiftData.
        _ = folder.bookManifest?.contents
        for entry in folder.entries {
            _ = entry.content?.tokens
            if tombstones { writeEntryTombstone(entry, in: context) }
            deleteNotes(ofEntry: entry.id, in: context)
            afterSave.append(AudioQueue.forgetRecords(entryID: entry.id, in: context))
        }
        if tombstones { writeFolderTombstone(folder, in: context) }
        context.delete(folder)
        do {
            try save(context)
        } catch {
            // Nothing of the deletion may stay pending: a later save or an autosave would finish it and the
            // files would never be removed. The context was saved above, so this is all it holds.
            context.rollback()
            throw error
        }
        afterSave.forEach { $0() }
        books.removeFiles(of: id)
        if let coverName { CoverImageManager.shared.deleteImage(named: coverName) }
    }

    /// - Parameter tombstone: as `tombstones` for a folder.
    static func delete(
        _ entry: Entry, in context: ModelContext, tombstone: Bool = true,
        discard: (URL) -> Void = { try? FileManager.default.removeItem(at: $0) }
    ) {
        if tombstone { writeEntryTombstone(entry, in: context) }
        removeEntryFiles(entry, discard)
        deleteNotes(ofEntry: entry.id, in: context)
        AudioQueue.forget(entryID: entry.id, in: context, discard: discard)
        context.delete(entry)
    }

    static func delete(_ note: Note, in context: ModelContext, tombstone: Bool = true) {
        if tombstone { writeNoteTombstone(note, in: context) }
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

    private static func writeFolderTombstone(_ folder: Folder, in context: ModelContext) {
        let tombstone = Tombstone(
            id: folder.id,
            entityType: "folder",
            deletedAt: .now,
            version: folder.version + 1
        )
        context.insert(tombstone)
    }

    private static func writeEntryTombstone(_ entry: Entry, in context: ModelContext) {
        let tombstone = Tombstone(
            id: entry.id,
            entityType: "entry",
            deletedAt: .now,
            version: entry.version + 1
        )
        context.insert(tombstone)
    }

    private static func writeNoteTombstone(_ note: Note, in context: ModelContext) {
        let tombstone = Tombstone(
            id: note.id,
            entityType: "note",
            deletedAt: .now,
            version: note.version + 1
        )
        context.insert(tombstone)
    }

    private static func removeEntryFiles(_ entry: Entry, _ discard: (URL) -> Void) {
        AudioLibrary.supersede(entry.id)
        if let url = entry.audioFileURL { discard(AudioLibrary.file(of: url)) }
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
