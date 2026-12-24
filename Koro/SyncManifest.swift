import Foundation
import KoroLibrary
import SwiftData

/// What a device says about its library in the sync folder (`DeviceManifest`). Not the backup format.
nonisolated struct SyncManifest: Codable {
    var folders: [FolderItem]
    var entries: [EntryItem]
    var tombstones: [TombstoneRecord]
    /// Notes are small, so they travel in the manifest whole.
    var notes: [NoteRecord]?

    struct FolderItem: LibraryRecordItem {
        var record: FolderRecord
        /// The hashes of the book's files, which its data names too: what to keep in the folder is known from the manifests
        /// alone. Set when the manifest is published.
        var bookResources: [String]? = nil
    }

    struct EntryItem: LibraryRecordItem {
        var record: EntryRecord
        /// The file of `audioHash` was in the sync folder when this was published. When it was not, the record is taken
        /// without waiting for it.
        var audioIsShared: Bool = false
    }

    struct TombstoneRecord: Codable {
        let id: UUID
        let entityType: String
        let version: Int64
        let deletedAt: Date
    }

    // MARK: - Build from local SwiftData context

    /// - Parameter sharedAudio: the hashes of the audio in the sync folder.
    @MainActor
    static func build(from context: ModelContext, sharedAudio: Set<String> = []) -> SyncManifest? {
        let interval = BooksPerf.begin("sync.manifest.build")
        defer { interval.end() }
        let folderDesc = FetchDescriptor<Folder>()
        let entryDesc = FetchDescriptor<Entry>()
        let tombstoneDesc = FetchDescriptor<Tombstone>()

        guard let folders = try? context.fetch(folderDesc),
            let entries = try? context.fetch(entryDesc),
            let tombstones = try? context.fetch(tombstoneDesc),
            let notes = try? context.fetch(FetchDescriptor<Note>())
        else { return nil }

        let folderRecords = folders.map { FolderItem(record: FolderRecord($0)) }
        let entryRecords = entries.map {
            EntryItem(record: EntryRecord($0), audioIsShared: $0.audioHash.map(sharedAudio.contains) ?? false)
        }

        let tombstoneRecords = tombstones.map { t in
            TombstoneRecord(id: t.id, entityType: t.entityType, version: t.version, deletedAt: t.deletedAt)
        }

        let noteRecords = notes.map { NoteRecord($0) }

        let manifest = SyncManifest(
            folders: folderRecords, entries: entryRecords, tombstones: tombstoneRecords, notes: noteRecords)
        let folderTombs = tombstoneRecords.filter { $0.entityType == "folder" }.count
        let entryTombs = tombstoneRecords.filter { $0.entityType == "entry" }.count
        let noteTombs = tombstoneRecords.filter { $0.entityType == "note" }.count
        syncLog(
            .manifest,
            "SyncManifest.build: folders=\(folderRecords.count) entries=\(entryRecords.count) notes=\(noteRecords.count) tombstones(folder=\(folderTombs), entry=\(entryTombs), note=\(noteTombs))"
        )
        return manifest
    }
}
