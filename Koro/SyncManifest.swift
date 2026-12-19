import Foundation
import SwiftData

// MARK: - SyncManifest (on-wire, not SAF/backup format)

nonisolated struct SyncManifest: Codable {
    var folders: [FolderRecord]
    var entries: [EntryRecord]
    var tombstones: [TombstoneRecord]
    /// Optional for wire compatibility: peers built before notes existed omit the key.
    var notes: [NoteRecord]?

    struct FolderRecord: Codable {
        let id: UUID
        let name: String
        let createdAt: Date
        let version: Int64
        let observedVersion: Int64
        let updatedAt: Date
        let iconName: String
        let coverImageName: String?
        let coverHash: String?
        let sortOrder: Int
        var continuousPlayback: Bool
        var continuousPlaybackUpdatedAt: Date?
        // Book metadata. The resume entry is dated by its own date, as `continuousPlayback`.
        var kind: FolderKind = .collection
        var credits: [Credit] = []
        var language: String? = nil
        var folderDescription: String? = nil
        var lastEntryID: UUID? = nil
        var lastEntryUpdatedAt: Date? = nil
        /// A book's one reading place, whole; it carries its own date.
        var readingPlace: BookReadingPlace? = nil
    }

    struct EntryRecord: Codable {
        let id: UUID
        let folderId: UUID?
        let title: String
        let createdAt: Date
        let version: Int64
        let observedVersion: Int64
        let updatedAt: Date
        let sortOrder: Int
        let fileSize: Int64?
        let audioHash: String?
        // A missing key identifies older peers. Empty data represents absent timings.
        let tokensHash: String?
        let importedAudio: Bool?
        let bodyHash: String?
        let lastPosition: TimeInterval?
        let lastPositionUpdatedAt: Date?
        var lastPositionAudioHash: String?
        var textOffset: Int?
        var textOffsetUpdatedAt: Date?
        var finishedAt: Date?
        var finishedUpdatedAt: Date?
        // Content. The document itself and its source references travel with documents (step 5), not here.
        var contentKind: EntryContentKind = .markdown
        var documentHash: String? = nil
        var renderedTextLength: Int? = nil
        var isPrimary: Bool = true
        // Text identity of the entry's main flow and of the coordinates made in it.
        var projectionVersion: Int? = nil
        var renderedTextHash: String? = nil
        var textOffsetProjectionVersion: Int? = nil
        var textOffsetTextHash: String? = nil
        var tokensProjectionVersion: Int? = nil
        var tokensTextHash: String? = nil
        var tokensAudioHash: String? = nil
    }

    /// Notes are small, so they travel inline in the manifest (no separate resource transfer).
    struct NoteRecord: Codable {
        let id: UUID
        let entryId: UUID
        let quote: String
        let comment: String
        let rangeLocation: Int
        let rangeLength: Int
        let createdAt: Date
        let updatedAt: Date
        let version: Int64
        let observedVersion: Int64
        var projectionVersion: Int? = nil
        var renderedTextHash: String? = nil
    }

    struct TombstoneRecord: Codable {
        let id: UUID
        let entityType: String
        let version: Int64
        let deletedAt: Date
    }

    /// A manifest without a library: what a refused peer is sent.
    static let empty = SyncManifest(folders: [], entries: [], tombstones: [], notes: [])

    // MARK: - Build from local SwiftData context

    @MainActor
    static func build(from context: ModelContext) -> SyncManifest? {
        let folderDesc = FetchDescriptor<Folder>()
        let entryDesc = FetchDescriptor<Entry>()
        let tombstoneDesc = FetchDescriptor<Tombstone>()

        guard let folders = try? context.fetch(folderDesc),
            let entries = try? context.fetch(entryDesc),
            let tombstones = try? context.fetch(tombstoneDesc),
            let notes = try? context.fetch(FetchDescriptor<Note>()),
            let books = try? BookExclusion(in: context)
        else { return nil }

        // Books do not sync yet (step 5): their folders, entries and notes are not in the manifest.
        let syncedFolders = folders.filter { !books.excludes(folder: $0.id) }
        let syncedEntries = entries.filter { !books.excludes(entry: $0.id, folder: $0.folder?.id) }
        let syncedNotes = notes.filter { !books.entries.contains($0.entryId) }

        let folderRecords = syncedFolders.map { f in
            FolderRecord(
                id: f.id,
                name: f.name,
                createdAt: f.createdAt,
                version: f.version,
                observedVersion: f.observedVersion,
                updatedAt: f.updatedAt,
                iconName: f.iconName,
                coverImageName: f.coverImageName,
                coverHash: f.coverHash,
                sortOrder: f.sortOrder,
                continuousPlayback: f.continuousPlayback,
                continuousPlaybackUpdatedAt: f.continuousPlaybackUpdatedAt,
                kind: f.kind,
                credits: f.credits,
                language: f.language,
                folderDescription: f.folderDescription,
                lastEntryID: f.lastEntryID,
                lastEntryUpdatedAt: f.lastEntryUpdatedAt,
                readingPlace: f.readingPlace
            )
        }

        let entryRecords = syncedEntries.map { e in
            // Seconds of other audio are not passed on: a peer that doesn't check the hash would use them.
            let sendsSeconds = e.lastPosition == nil || e.position.secondsBelong(to: e.audioHash)
            return EntryRecord(
                id: e.id,
                folderId: e.folder?.id,
                title: e.title,
                createdAt: e.createdAt,
                version: e.version,
                observedVersion: e.observedVersion,
                updatedAt: e.updatedAt,
                sortOrder: e.sortOrder,
                fileSize: e.fileSize,
                audioHash: e.audioHash,
                tokensHash: e.tokensHash,
                importedAudio: e.preservesAudioOnEdit,
                bodyHash: e.bodyHash,
                lastPosition: sendsSeconds ? e.lastPosition : nil,
                lastPositionUpdatedAt: sendsSeconds ? e.lastPositionUpdatedAt : nil,
                lastPositionAudioHash: sendsSeconds ? e.lastPositionAudioHash : nil,
                textOffset: e.textOffset,
                textOffsetUpdatedAt: e.textOffsetUpdatedAt,
                finishedAt: e.finishedAt,
                finishedUpdatedAt: e.finishedUpdatedAt,
                contentKind: e.contentKind,
                documentHash: e.documentHash,
                renderedTextLength: e.renderedTextLength,
                isPrimary: e.isPrimary,
                projectionVersion: e.projectionVersion,
                renderedTextHash: e.renderedTextHash,
                textOffsetProjectionVersion: e.textOffsetProjectionVersion,
                textOffsetTextHash: e.textOffsetTextHash,
                tokensProjectionVersion: e.tokensProjectionVersion,
                tokensTextHash: e.tokensTextHash,
                tokensAudioHash: e.tokensAudioHash == Entry.pendingTimingsAudio ? nil : e.tokensAudioHash
            )
        }

        let tombstoneRecords = tombstones.map { t in
            TombstoneRecord(id: t.id, entityType: t.entityType, version: t.version, deletedAt: t.deletedAt)
        }

        let noteRecords = syncedNotes.map { n in
            NoteRecord(
                id: n.id,
                entryId: n.entryId,
                quote: n.quote,
                comment: n.comment,
                rangeLocation: n.rangeLocation,
                rangeLength: n.rangeLength,
                createdAt: n.createdAt,
                updatedAt: n.updatedAt,
                version: n.version,
                observedVersion: n.observedVersion,
                projectionVersion: n.projectionVersion,
                renderedTextHash: n.renderedTextHash
            )
        }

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
