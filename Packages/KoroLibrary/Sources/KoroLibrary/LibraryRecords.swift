import BookImport
import Foundation

/// What sync and a backup say about a folder, an entry and a note: one description, made from the model in one place.
/// Each adds what only it needs (`SyncManifest`, `BackupManifest`). A new stored field belongs here, or in the list of
/// `CarriedFieldTests` as one that stays on the device.

/// A record that is taken or left whole.
nonisolated protocol LibraryRecord: Codable, Sendable {
    var id: UUID { get }
    var version: Int64 { get }
    var observedVersion: Int64 { get }
    var updatedAt: Date { get }
    /// What decides between records of the same version and date, in the order `SyncEngine.winner` compares it.
    var compared: [String] { get }
}

/// A record with what sync or a backup adds to it. The record's fields read as its own.
@dynamicMemberLookup
nonisolated protocol LibraryRecordItem: LibraryRecord {
    associatedtype Record: LibraryRecord
    var record: Record { get set }
}

nonisolated extension LibraryRecordItem {
    var id: UUID { record.id }
    var version: Int64 { record.version }
    var observedVersion: Int64 { record.observedVersion }
    var updatedAt: Date { record.updatedAt }
    var compared: [String] { record.compared }

    subscript<Value>(dynamicMember field: WritableKeyPath<Record, Value>) -> Value {
        get { record[keyPath: field] }
        set { record[keyPath: field] = newValue }
    }
}

nonisolated struct FolderRecord: LibraryRecord {
    var id: UUID
    var name: String
    var createdAt: Date
    var version: Int64
    var observedVersion: Int64
    var updatedAt: Date
    var iconName: String
    /// The folder's cover, though its file may not be on this device yet.
    var coverHash: String?
    var sortOrder: Int
    var continuousPlayback: Bool
    var continuousPlaybackUpdatedAt: Date?
    // Book metadata. The resume entry is dated by its own date, as `continuousPlayback`.
    var kind: FolderKind = .collection
    var credits: [Credit] = []
    var language: String? = nil
    var folderDescription: String? = nil
    var lastEntryID: UUID? = nil
    var lastEntryUpdatedAt: Date? = nil
    var lastActivityAt: Date
    /// A book's one reading place, whole; it carries its own date.
    var readingPlace: BookReadingPlace? = nil
    /// The hash of the book's shared data; nil for a folder that is not an imported book. A device without the
    /// book fetches the data, the documents and the resources; one with the same hash fetches nothing.
    var bookDataHash: String? = nil
    /// The book's voice and speed with their date; nil for a folder that has none.
    var speechSettings: BookSpeechSettings? = nil

    var compared: [String] {
        [name, iconName, "\(sortOrder)", kind.rawValue, language ?? "", folderDescription ?? ""]
    }
}

nonisolated struct EntryRecord: LibraryRecord {
    var id: UUID
    var folderId: UUID?
    var title: String
    var createdAt: Date
    var version: Int64
    var observedVersion: Int64
    var updatedAt: Date
    var sortOrder: Int
    var fileSize: Int64?
    var audioHash: String?
    // Empty data represents absent timings.
    var tokensHash: String?
    /// What the audio was made with; present with `audioHash`, never without it.
    var audioOrigin: AudioOrigin?
    /// Where the chapter's audio is meant to come from, dated by its own date.
    var audioSource: AudioSource = .book
    var audioSourceUpdatedAt: Date? = nil
    var bodyHash: String?
    var lastPosition: TimeInterval?
    var lastPositionUpdatedAt: Date?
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

    var compared: [String] {
        [title, "\(sortOrder)", folderId?.uuidString ?? "", bodyHash ?? ""]
    }
}

nonisolated struct NoteRecord: LibraryRecord {
    var id: UUID
    var entryId: UUID
    var quote: String
    var comment: String
    var rangeLocation: Int
    var rangeLength: Int
    var createdAt: Date
    var updatedAt: Date
    var version: Int64
    var observedVersion: Int64
    var projectionVersion: Int? = nil
    var renderedTextHash: String? = nil

    var compared: [String] {
        [entryId.uuidString, quote, comment]
    }
}

// MARK: - From the models

@MainActor
extension FolderRecord {
    init(_ f: Folder) {
        self.init(
            id: f.id,
            name: f.name,
            createdAt: f.createdAt,
            version: f.version,
            observedVersion: f.observedVersion,
            updatedAt: f.updatedAt,
            iconName: f.iconName,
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
            lastActivityAt: f.lastActivityAt,
            readingPlace: f.readingPlace,
            bookDataHash: f.bookDataHash,
            speechSettings: f.speechSettings
        )
    }
}

@MainActor
extension EntryRecord {
    init(_ e: Entry) {
        // Seconds of other audio are not passed on: they mean nothing in it.
        let sendsSeconds = e.lastPosition == nil || e.position.secondsBelong(to: e.audioHash)
        self.init(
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
}

@MainActor
extension NoteRecord {
    init(_ n: Note) {
        self.init(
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
}

// MARK: - Into the models

nonisolated extension Folder {
    /// The folder's descriptive fields, which follow the folder's version like its name.
    func takeBookMetadata(of r: FolderRecord) {
        kind = r.kind
        credits = r.credits
        language = r.language
        folderDescription = r.folderDescription
    }
}

nonisolated extension Entry {
    /// The content kind, the progress length and the text identity fields of the record. The document and the word
    /// timings come as files.
    func takeContentFields(of r: EntryRecord) {
        contentKind = r.contentKind
        documentHash = r.documentHash
        renderedTextLength = r.renderedTextLength
        isPrimary = r.isPrimary
        // A Markdown entry's identity is that of the text this device holds: `replaceBody` and
        // `recordBodyIdentity` set it. Only a document, which this device does not project itself, takes the
        // record's.
        if r.contentKind != .markdown {
            projectionVersion = r.projectionVersion
            renderedTextHash = r.renderedTextHash
        }
        // The identities of the position and of the timings are not here: each is taken with the value it
        // describes (`ReadingPosition` and `Entry.setTimings`), which merge on their own terms.
    }
}

nonisolated extension Note {
    /// The record's note, in its version.
    convenience init(_ r: NoteRecord) {
        self.init(id: r.id, entryId: r.entryId, quote: r.quote, range: NSRange(), createdAt: r.createdAt)
        takeContents(of: r)
        updatedAt = r.updatedAt
        version = r.version
        observedVersion = max(r.observedVersion, r.version)
    }

    /// Everything but the date and the version, which sync and a restore set each in its own way.
    func takeContents(of r: NoteRecord) {
        entryId = r.entryId
        quote = r.quote
        comment = r.comment
        rangeLocation = r.rangeLocation
        rangeLength = r.rangeLength
        projectionVersion = r.projectionVersion
        renderedTextHash = r.renderedTextHash
    }
}
