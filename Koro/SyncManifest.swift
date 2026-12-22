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
        /// The hash of the book's shared data; nil for a folder that is not an imported book. A peer without the
        /// book asks for the data, the documents and the resources; with the same hash it asks for nothing.
        var bookDataHash: String? = nil
        /// The book's voice and speed with their date; nil for a folder that has none.
        var speechSettings: BookSpeechSettings? = nil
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
        /// What the audio was made with; present with `audioHash`, never without it.
        let audioOrigin: AudioOrigin?
        /// Where the chapter's audio is meant to come from, dated by its own date.
        var audioSource: AudioSource = .book
        var audioSourceUpdatedAt: Date? = nil
        /// This device wants the file of `audioHash`: its audio is missing here, or the user asked for freed audio.
        /// Worked out from the local state each time the manifest is built; never stored, never merged and never
        /// part of the record's version. Freed audio does not set it until the user asks (docs/books-speech.md,
        /// decision 19).
        var wantsAudio: Bool = false
        /// The file of `audioHash` was in the sync folder when this was published. When it was not, the record is taken
        /// without waiting for it.
        var audioIsShared: Bool = false
        let bodyHash: String?
        let lastPosition: TimeInterval?
        let lastPositionUpdatedAt: Date?
        var lastPositionAudioHash: String?
        var textOffset: Int?
        var textOffsetUpdatedAt: Date?
        var finishedAt: Date?
        var finishedUpdatedAt: Date?
        // Content. The document itself travels as a resource, and the source references with the book's data.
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
        var deletedRecordings: [String] = []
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

        let folderRecords = folders.map { f in
            FolderRecord(
                id: f.id,
                name: f.name,
                createdAt: f.createdAt,
                version: f.version,
                observedVersion: f.observedVersion,
                updatedAt: f.updatedAt,
                iconName: f.iconName,
                coverImageName: f.coverImageName,
                // The folder's cover, though its file may not be here yet.
                coverHash: f.awaitedCoverHash ?? f.coverHash,
                sortOrder: f.sortOrder,
                continuousPlayback: f.continuousPlayback,
                continuousPlaybackUpdatedAt: f.continuousPlaybackUpdatedAt,
                kind: f.kind,
                credits: f.credits,
                language: f.language,
                folderDescription: f.folderDescription,
                lastEntryID: f.lastEntryID,
                lastEntryUpdatedAt: f.lastEntryUpdatedAt,
                readingPlace: f.readingPlace,
                bookDataHash: f.bookDataHash,
                speechSettings: f.speechSettings
            )
        }

        let entryRecords = entries.map { e in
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
                audioOrigin: e.audioOrigin,
                audioSource: e.audioSource,
                audioSourceUpdatedAt: e.audioSourceUpdatedAt,
                wantsAudio: e.audioHash != nil && e.localAudioState == .missing,
                audioIsShared: e.audioHash.map(sharedAudio.contains) ?? false,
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
                tokensAudioHash: e.tokensAudioHash,
                deletedRecordings: e.deletedRecordings
            )
        }

        let tombstoneRecords = tombstones.map { t in
            TombstoneRecord(id: t.id, entityType: t.entityType, version: t.version, deletedAt: t.deletedAt)
        }

        let noteRecords = notes.map { n in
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
