import Foundation
import KoroLibrary
import SwiftData

/// Central deletion utility. Always use this instead of calling modelContext.delete directly.
/// Ensures files are cleaned up and tombstones are written. They are written whether or not the device syncs and are
/// kept for good: a device that was away, or its old manifest, would otherwise bring back what was deleted.
enum DeletionService {

    // MARK: - The user's deletions

    /// Deletes a folder with everything in it, stored whole or not at all. The files, those of a book included, go only
    /// after the save: a save that fails, or a kill before it, leaves the folder with its files.
    /// - Parameter tombstones: those of another device, when the deletion comes from it: they are stored with the deletion
    ///   as they are. One written here would be of a higher version and win over an edit the deletion must lose to.
    static func delete(
        _ folder: Folder, in context: ModelContext, books: BookStorage = BookStorage(), tombstones: [Tombstone]? = nil,
        save: (ModelContext) throws -> Void = { try $0.save() }
    ) throws {
        let id = folder.id
        let isBook = folder.hasImportedBook
        try LibraryTransaction.run(in: context, save: save) { transaction in
            _ = folder.bookManifest?.contents
            for entry in folder.entries { load(entry) }
            remove(
                folder, in: context, tombstones: tombstones == nil, discard: transaction.discards,
                release: { id in transaction.afterStoring { release(id) } })
            for tombstone in tombstones ?? [] { context.insert(tombstone) }
            if isBook { transaction.afterStoring { books.removeFiles(of: id) } }
        }
    }

    /// Deletes an entry with its files, stored whole or not at all.
    static func delete(
        _ entry: Entry, in context: ModelContext, save: (ModelContext) throws -> Void = { try $0.save() }
    ) throws {
        try LibraryTransaction.run(in: context, save: save) { transaction in
            load(entry)
            remove(
                entry, in: context, tombstone: true, discard: transaction.discards,
                release: { id in transaction.afterStoring { release(id) } })
        }
    }

    /// Deletes a note.
    static func delete(
        _ note: Note, in context: ModelContext, save: (ModelContext) throws -> Void = { try $0.save() }
    ) throws {
        try LibraryTransaction.run(in: context, save: save) { _ in remove(note, in: context, tombstone: true) }
    }

    /// Loads what goes with the entry: a rollback of unloaded objects traps in SwiftData.
    private static func load(_ entry: Entry) { _ = entry.content?.tokens }

    // MARK: - Deletions within a larger change

    /// Marks an ordinary folder deleted in the context, for a merge that saves itself.
    /// - Parameters:
    ///   - tombstones: as in `delete`.
    ///   - discard: gets the files, to delete them once the context is saved.
    ///   - release: ends the work for an entry; a transaction does it once the deletion is stored.
    static func remove(
        _ folder: Folder, in context: ModelContext, tombstones: Bool, discard: (URL) -> Void,
        release: (UUID) -> Void = { release($0) }
    ) {
        for entry in folder.entries {
            // The folder's cascade deletes the entry itself, but writes no tombstone and knows of no files.
            removeBelongings(of: entry, in: context, tombstone: tombstones, discard: discard, release: release)
        }
        if tombstones { writeFolderTombstone(folder, in: context) }
        if let cover = CoverImageManager.shared.getURL(for: folder.coverImageName) { discard(cover) }
        context.delete(folder)
    }

    /// As above, for an entry.
    static func remove(
        _ entry: Entry, in context: ModelContext, tombstone: Bool, discard: (URL) -> Void,
        release: (UUID) -> Void = { release($0) }
    ) {
        removeBelongings(of: entry, in: context, tombstone: tombstone, discard: discard, release: release)
        context.delete(entry)
    }

    /// Ends what still runs for a deleted entry, and drops the results of what reads its audio.
    private static func release(_ entryID: UUID) {
        AudioLibrary.announceDeletion(of: entryID)
    }

    private static func removeBelongings(
        of entry: Entry, in context: ModelContext, tombstone: Bool, discard: (URL) -> Void, release: (UUID) -> Void
    ) {
        if tombstone { writeEntryTombstone(entry, in: context) }
        if let url = entry.audioFileURL { discard(url) }
        deleteNotes(ofEntry: entry.id, in: context)
        for copy in deleteAudioWork(ofEntry: entry.id, in: context) { discard(copy) }
        release(entry.id)
    }

    /// Deletes the entry's job and chosen file in the context only. Returns the copies of the chosen file, to be removed
    /// once that is saved.
    private static func deleteAudioWork(ofEntry entryID: UUID, in context: ModelContext) -> [URL] {
        let jobs = FetchDescriptor<AudioJob>(predicate: #Predicate { $0.entryID == entryID })
        for job in (try? context.fetch(jobs)) ?? [] { context.delete(job) }
        let files = FetchDescriptor<ChosenAudioFile>(predicate: #Predicate { $0.entryID == entryID })
        return ((try? context.fetch(files)) ?? []).map { file in
            defer { context.delete(file) }
            return file.copyURL()
        }
    }

    /// As above, for a note.
    static func remove(_ note: Note, in context: ModelContext, tombstone: Bool) {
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
}
