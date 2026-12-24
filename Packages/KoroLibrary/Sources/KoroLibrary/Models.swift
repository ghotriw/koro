import BookImport
import Foundation
import SwiftData

// MARK: - Versionable protocol

public nonisolated protocol Versionable: AnyObject {
    var version: Int64 { get set }
    var observedVersion: Int64 { get set }
    var updatedAt: Date { get set }
}

extension Versionable {
    public func markAsUpdated() {
        version = max(version, observedVersion) + 1
        updatedAt = .now
    }
}

// MARK: - Order

public nonisolated protocol Orderable {
    var id: UUID { get }
    var createdAt: Date { get }
    var sortOrder: Int { get }
}

nonisolated extension Orderable {
    /// Whether this element comes before `other` in the order of `inLibraryOrder`.
    public func precedes(_ other: some Orderable) -> Bool {
        if sortOrder != other.sortOrder { return sortOrder < other.sortOrder }
        if createdAt != other.createdAt { return createdAt < other.createdAt }
        return id.uuidString < other.id.uuidString
    }
}

nonisolated extension Sequence where Element: Orderable {
    /// The order of every list and of playback. Two devices can give equal `sortOrder` values.
    /// The keys are read once per element and the plain values are sorted: reading them inside the comparator costs
    /// three property reads and two strings per comparison, which took 46 ms for 382 chapters of a book (see
    /// experiments/books/MEASUREMENTS.md, "Long book").
    public func inLibraryOrder() -> [Element] {
        let keyed = map { (key: ($0.sortOrder, $0.createdAt, $0.id.uuidString), element: $0) }
        return keyed.sorted { $0.key < $1.key }.map(\.element)
    }
}

nonisolated extension Sequence where Element == Folder {
    /// The order of the library: what was read, listened to or added last comes first. Equal dates fall back to
    /// `inLibraryOrder`.
    public func byLastActivity() -> [Folder] {
        let keyed = inLibraryOrder().enumerated().map { (date: $1.lastActivityAt, index: $0, folder: $1) }
        return keyed.sorted { ($1.date, $0.index) < ($0.date, $1.index) }.map(\.folder)
    }
}

// MARK: - Book vocabulary

/// What a folder is. Decides the screen, progress, the default of continuous playback and the next-entry policy,
/// nothing else (see `docs/books-library.md`, decision 9).
public nonisolated enum FolderKind: String, Codable, CaseIterable, Sendable {
    case collection
    case book
}

/// How an entry's content is read. Explicit; never inferred from the folder.
public nonisolated enum EntryContentKind: String, Codable, CaseIterable, Sendable {
    case markdown
    case document
    case none
}

/// A name and a role such as author, editor or producer.
public nonisolated struct Credit: Codable, Hashable, Sendable {
    public var name: String
    var role: String

    init(name: String, role: String) {
        self.name = name
        self.role = role
    }
}

// MARK: - Folder

@Model
public nonisolated final class Folder: Versionable, Orderable {
    @Attribute(.unique) public var id: UUID
    public var name: String
    public var createdAt: Date
    public var updatedAt: Date
    public var sortOrder: Int = 0
    public var coverImageName: String?
    public var iconName: String = "folder.fill"

    // Sync fields
    public var version: Int64 = 0
    public var observedVersion: Int64 = 0
    var coverHash: String?
    /// The cover the folder's record names while its file has not arrived; the image here is an older one or none.
    var awaitedCoverHash: String?

    // Dated fields: synced by their own date, whatever the record's version.
    /// On for every folder, new or imported, until the user turns it off. The date merges it between devices.
    public var continuousPlayback: Bool = true
    var continuousPlaybackUpdatedAt: Date?

    // Book metadata. Merged with the folder's version like `name`; `lastEntryID` is dated by its own date.
    public var kind: FolderKind = FolderKind.collection
    public var credits: [Credit] = []
    /// The default language, a BCP 47 tag.
    var language: String?
    var folderDescription: String?
    /// The chapter to resume, with the date the user last made it the one. Dated fields: see `mergeLastEntry`.
    public var lastEntryID: UUID?
    var lastEntryUpdatedAt: Date?
    /// When the user last read or listened to something in the folder, or added it or an entry to it. Opening alone
    /// does not count. Orders the library (`byLastActivity`); the later date wins between devices.
    public internal(set) var lastActivityAt: Date = Date.distantPast

    /// The book's voice and speed with one date, stored as these fields; use `speechSettings`. Nil for a collection.
    var speechVoice: String?
    var speechSpeed: Double?
    var speechUpdatedAt: Date?

    /// The hash of the book's shared data (`BookDataPayload`): contents, resources, source descriptor and the
    /// chapters' source references. What sync compares to tell whether a peer holds the same book, so a sync with no
    /// changes never loads `bookManifest`. Nil for a folder without an imported book.
    var bookDataHash: String?

    /// A book's one reading place, stored as the fields of `BookReadingPlace`; use `readingPlace`. A collection
    /// does not use it.
    var readingEntryID: UUID?
    var readingOffset: Int?
    var readingProjectionVersion: Int?
    var readingTextHash: String?
    var readingUpdatedAt: Date?

    @Relationship(deleteRule: .cascade)
    public var entries: [Entry] = []

    /// The imported book's own data. Only a folder with an imported book has one. Deleting the folder deletes it.
    @Relationship(deleteRule: .cascade)
    public var bookManifest: BookManifest?

    init(
        id: UUID = UUID(), name: String, createdAt: Date = .now, updatedAt: Date = .now, sortOrder: Int = 0,
        coverImageName: String? = nil, iconName: String = "folder.fill"
    ) {
        self.id = id
        self.name = name
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.sortOrder = sortOrder
        self.coverImageName = coverImageName
        self.iconName = iconName
        self.lastActivityAt = createdAt
    }

    /// The user read, listened to or added something here.
    public func noteActivity(now: Date = .now) {
        mergeActivity(now)
    }

    /// Takes another copy's activity if it is later.
    func mergeActivity(_ date: Date) {
        if date > lastActivityAt { lastActivityAt = date }
    }

    /// The user's change. Dated after the stored date even when this clock is behind the device that set it, so
    /// the change is never silently ignored.
    func setContinuousPlayback(_ value: Bool, now: Date = .now) {
        mergeContinuousPlayback(value, updatedAt: dateOfChange(now, after: continuousPlaybackUpdatedAt))
    }

    /// Applies the choice made in the folder's properties. Writes only when it differs from what the folder does
    /// now, so a new folder keeps its undated default unless the toggle is off. Returns whether it changed.
    @discardableResult
    func applyContinuousPlaybackChoice(_ value: Bool, now: Date = .now) -> Bool {
        guard value != continuousPlayback else { return false }
        setContinuousPlayback(value, now: now)
        return true
    }

    /// The chapter the user last played or read. Dated after the stored date, as `setContinuousPlayback`.
    public func setLastEntry(_ id: UUID?, now: Date = .now) {
        mergeLastEntry(id, updatedAt: dateOfChange(now, after: lastEntryUpdatedAt))
    }

    /// Takes another copy's resume entry, including a cleared one, if it was set later.
    func mergeLastEntry(_ id: UUID?, updatedAt date: Date?) {
        guard let date, date > (lastEntryUpdatedAt ?? .distantPast) else { return }
        lastEntryID = id
        lastEntryUpdatedAt = date
    }

    /// The book's reading place, whole: chapter, offset, the chapter's text identity and one date. Nil until the
    /// book has one. Set only through `setReadingPlace` and `mergeReadingPlace`, so its parts never come apart.
    public var readingPlace: BookReadingPlace? {
        guard let readingEntryID, let readingOffset, let readingProjectionVersion, let readingTextHash,
            let readingUpdatedAt
        else { return nil }
        return BookReadingPlace(
            entryID: readingEntryID, offset: readingOffset, projectionVersion: readingProjectionVersion,
            textHash: readingTextHash, updatedAt: readingUpdatedAt)
    }

    private func store(_ place: BookReadingPlace?) {
        if readingEntryID != place?.entryID { readingEntryID = place?.entryID }
        if readingOffset != place?.offset { readingOffset = place?.offset }
        if readingProjectionVersion != place?.projectionVersion { readingProjectionVersion = place?.projectionVersion }
        if readingTextHash != place?.textHash { readingTextHash = place?.textHash }
        if readingUpdatedAt != place?.updatedAt { readingUpdatedAt = place?.updatedAt }
    }

    /// The user read, named or listened to `offset` of the primary chapter `chapter`. Made in the chapter's text as
    /// it is now, and dated after the stored place even when this clock is behind the device that set it. The
    /// same place again changes nothing, so it does not move the date.
    public func setReadingPlace(chapter: Entry, offset: Int, now: Date = .now) {
        // It never points to an auxiliary chapter: those open in a sheet and hold no place.
        guard chapter.isPrimary else { return }
        let identity = chapter.textIdentity
        let length = chapter.renderedTextLength ?? chapter.projection.text.utf16.count
        let offset = max(0, min(offset, length))
        if let stored = readingPlace, stored.entryID == chapter.id, stored.offset == offset,
            stored.identity == identity
        {
            return
        }
        store(
            BookReadingPlace(
                entryID: chapter.id, offset: offset, projectionVersion: identity.version, textHash: identity.hash,
                updatedAt: dateOfChange(now, after: readingUpdatedAt)))
    }

    /// Takes another copy's reading place whole when it is newer, and only when it means something here: its
    /// chapter is a primary chapter of this book and has the text identity the place was made in. Otherwise the
    /// local place stays. Returns whether it was taken.
    @discardableResult
    func mergeReadingPlace(_ other: BookReadingPlace?) -> Bool {
        guard let other, other.updatedAt > (readingUpdatedAt ?? .distantPast),
            let chapter = entries.first(where: { $0.id == other.entryID }), chapter.isPrimary,
            chapter.textIdentity == other.identity
        else { return false }
        store(other)
        return true
    }

    /// Takes another copy's setting if it was changed later. A copy without a date never set it.
    func mergeContinuousPlayback(_ value: Bool, updatedAt date: Date?) {
        guard let date, date > (continuousPlaybackUpdatedAt ?? .distantPast) else { return }
        continuousPlayback = value
        continuousPlaybackUpdatedAt = date
    }
}

/// A book's one reading place: a primary chapter, a UTF-16 offset in that chapter's main-flow projection, the text
/// identity the offset was made in, and one date. One value: sync and backup carry it whole and the newer date wins
/// whole. See "A book's reading place" in docs/books-plan.md.
public nonisolated struct BookReadingPlace: Codable, Equatable, Sendable {
    public var entryID: UUID
    public var offset: Int
    var projectionVersion: Int
    var textHash: String
    var updatedAt: Date

    public var identity: TextIdentity { TextIdentity(version: projectionVersion, hash: textHash) }
}

/// The date for the user's change of a dated field: `now`, or a millisecond after `stored` if that is later, so a
/// clock behind a peer's last change does not make the change vanish.
nonisolated func dateOfChange(_ now: Date, after stored: Date?) -> Date {
    max(now, (stored ?? .distantPast).addingTimeInterval(0.001))
}

// MARK: - Entry

@Model
public nonisolated final class Entry: Versionable, Orderable {
    @Attribute(.unique) public var id: UUID
    public var title: String
    public var body: String
    public var createdAt: Date
    public var updatedAt: Date
    public var sortOrder: Int = 0
    public var lastPosition: TimeInterval?
    /// The name of its audio file on this device, in the library's audio directory.
    var audioFileName: String?
    /// What the audio was made with, JSON; use `audioOrigin`. Set in the same save as `audioHash`.
    public var audioOriginData: Data?
    /// Where the chapter's audio is meant to come from, with its own date (`mergeAudioSource`).
    public var audioSource: AudioSource = AudioSource.book
    var audioSourceUpdatedAt: Date?
    /// Whether this device has the file of `audioHash`. Never sent.
    public var localAudioState: LocalAudioState = LocalAudioState.none

    // Sync fields
    public var version: Int64 = 0
    public var observedVersion: Int64 = 0
    public var audioHash: String?
    var bodyHash: String?
    public var fileSize: Int64?
    public var lastPositionUpdatedAt: Date?

    // The position's place in the text and the audio its seconds belong to; see `ReadingPosition`.
    public var textOffset: Int?
    public var textOffsetUpdatedAt: Date?
    var lastPositionAudioHash: String?

    // Dated fields, as in `Folder`.
    /// When the entry was last finished; nil means not finished.
    public var finishedAt: Date?
    var finishedUpdatedAt: Date?

    // Content. `body` holds Markdown text; a document's bytes and the word timings live in `content`.
    public var contentKind: EntryContentKind = EntryContentKind.markdown
    /// Hash of the document's bytes. Nil without a document.
    public var documentHash: String?
    /// Source href and fragment ranges (JSON), kept with the document.
    var sourceRefs: Data?
    /// UTF-16 length of the main-flow projection, for progress without loading the chapter.
    public var renderedTextLength: Int?
    /// False for an auxiliary chapter: continuous playback skips it.
    public var isPrimary: Bool = true
    /// Hash of the word timings (the hash of empty data without them), so a sync never loads `content`.
    public var tokensHash: String = FileHashing.emptyHash

    // Text identity: the projection version and `renderedTextHash`. The entry's own is that of its current main
    // flow; the others are the identity a coordinate was made in. Nil until a projection has produced one.
    var projectionVersion: Int?
    var renderedTextHash: String?
    var textOffsetProjectionVersion: Int?
    var textOffsetTextHash: String?
    var tokensProjectionVersion: Int?
    var tokensTextHash: String?
    /// The hash of the audio the timings were made for. Nil means unknown.
    var tokensAudioHash: String?

    /// The recordings the user deleted or replaced, by hash, once for each time. Another copy of the entry gives up its
    /// recording, which may be the only one, only to a copy that deleted it once more than it knows of
    /// (`AudioLibrary.fateOfRecording`).
    var deletedRecordings: [String] = []

    /// The last change of the text on this device, kept for re-anchoring notes after it. Not stored.
    @Transient var lastTextEdit: TextEdit?

    @Relationship(inverse: \Folder.entries)
    public var folder: Folder?

    /// The document's bytes and the word timings. Reached only when a chapter opens, never by lists or the sync
    /// manifest.
    @Relationship(deleteRule: .cascade)
    public var content: EntryContent?

    /// The word timings (JSON), kept in `content`. Setting them keeps `tokensHash` in step.
    public var tokens: Data? {
        get { content?.tokens }
        set {
            // New timings are of a text no identity names yet; `setTimings` names it. The same timings set again
            // keep theirs.
            if newValue != content?.tokens {
                tokensProjectionVersion = nil
                tokensTextHash = nil
                tokensAudioHash = nil
            }
            tokensHash = newValue.map { FileHashing.sha256(data: $0) } ?? FileHashing.emptyHash
            if let content {
                content.tokens = newValue
                if content.isEmpty {
                    self.content = nil
                    modelContext?.delete(content)
                }
            } else if let newValue {
                content = EntryContent(tokens: newValue)
            }
        }
    }

    /// Replaces the word timings together with the text and audio identity they were made in, so they never
    /// describe different things.
    func setTimings(_ data: Data?, projectionVersion: Int?, textHash: String?, audioHash: String? = nil) {
        tokens = data
        tokensProjectionVersion = projectionVersion
        tokensTextHash = textHash
        tokensAudioHash = audioHash
    }

    public init(
        id: UUID = UUID(), title: String, body: String, createdAt: Date = .now, updatedAt: Date = .now,
        sortOrder: Int = 0, folder: Folder? = nil
    ) {
        self.id = id
        self.title = title
        self.body = body
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.sortOrder = sortOrder
        self.folder = folder
    }

    /// The entry ended just now.
    public func markFinished(now: Date = .now) {
        let date = dateOfChange(now, after: finishedUpdatedAt)
        mergeFinished(at: date, updatedAt: date)
    }

    /// "Mark as unfinished": clears `finishedAt` by a date that wins over the stored one.
    public func markUnfinished(now: Date = .now) {
        mergeFinished(at: nil, updatedAt: dateOfChange(now, after: finishedUpdatedAt))
    }

    /// Takes another copy's `finishedAt`, including a cleared one, if it was set or cleared later.
    func mergeFinished(at value: Date?, updatedAt date: Date?) {
        guard let date, date > (finishedUpdatedAt ?? .distantPast) else { return }
        finishedAt = value
        finishedUpdatedAt = date
    }
}

// MARK: - Tombstone

@Model
public nonisolated final class Tombstone {
    @Attribute(.unique) public var id: UUID
    var entityType: String  // "folder" | "entry" | "note"
    var deletedAt: Date
    var version: Int64

    init(id: UUID, entityType: String, deletedAt: Date = .now, version: Int64) {
        self.id = id
        self.entityType = entityType
        self.deletedAt = deletedAt
        self.version = version
    }
}

// MARK: - WordToken

public nonisolated struct WordToken: Codable, Sendable {
    public let word: String
    public let nsRange: NSRange
    public let startTime: TimeInterval
    public let endTime: TimeInterval

    public init(word: String, nsRange: NSRange, startTime: TimeInterval, endTime: TimeInterval) {
        self.word = word
        self.nsRange = nsRange
        self.startTime = startTime
        self.endTime = endTime
    }
}

// MARK: - Note

/// A user-saved quote from an entry's text, optionally with a comment.
///
/// Linked to its entry by `entryId` (not a SwiftData relationship) so a note received via sync
/// can be stored before its entry has finished arriving. `rangeLocation`/`rangeLength` are offsets
/// in the *displayed* (Markdown-stripped) text — the same coordinate space as `WordToken.nsRange`.
/// `rangeLocation == NSNotFound` means the quote no longer exists in the entry text (body was edited).
@Model
public nonisolated final class Note: Versionable {
    @Attribute(.unique) public var id: UUID
    public var entryId: UUID
    public var quote: String
    public var comment: String = ""
    public var rangeLocation: Int
    var rangeLength: Int
    public var createdAt: Date
    public var updatedAt: Date

    /// The text identity the range was made or last re-anchored in. Nil until a projection has produced one.
    var projectionVersion: Int?
    var renderedTextHash: String?

    // Sync fields
    public var version: Int64 = 0
    public var observedVersion: Int64 = 0

    init(
        id: UUID = UUID(), entryId: UUID, quote: String, comment: String = "", range: NSRange, createdAt: Date = .now,
        updatedAt: Date = .now
    ) {
        self.id = id
        self.entryId = entryId
        self.quote = quote
        self.comment = comment
        self.rangeLocation = range.location
        self.rangeLength = range.length
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }

    public var range: NSRange? {
        rangeLocation == NSNotFound ? nil : NSRange(location: rangeLocation, length: rangeLength)
    }

    /// Text placed on the clipboard: the quote, followed by the comment if there is one.
    public var clipboardText: String {
        comment.isEmpty ? quote : "\(quote)\n\n\(comment)"
    }
}

// MARK: - EntryContent

/// What a chapter needs only when it opens: the document and the word timings. A model of its own, so lists, the
/// book screen and the sync manifest never load it. Step 6 of `docs/books-library.md` measures whether the two
/// should be split.
@Model
public nonisolated final class EntryContent {
    /// The chapter document, encoded by `BookImport`. Nil for Markdown entries.
    public var document: Data?
    /// The word timings, a JSON array of `WordToken`.
    public var tokens: Data?

    @Relationship(inverse: \Entry.content)
    var entry: Entry?

    init(document: Data? = nil, tokens: Data? = nil) {
        self.document = document
        self.tokens = tokens
    }

    var isEmpty: Bool { document == nil && tokens == nil }
}

// MARK: - BookManifest

/// An imported book's own data. One per book, owned by exactly one folder; never shared or moved. The contents
/// tree and the resource list are JSON, so `BookImport` types can change without touching the store schema.
@Model
public nonisolated final class BookManifest {
    /// The contents tree: `[BookContentsItem]` as JSON.
    public var contents: Data?
    /// The book's resources: `[BookResourceRef]` as JSON. The bytes are files named by hash in `Books/<folder ID>/`.
    var resources: Data?
    /// The source descriptor.
    var sourceFormat: String?
    var sourceHash: String?
    /// The name of the retained source file in the book's directory, when this device has it.
    var sourceFileName: String?
    /// Informational; never refuses anything.
    var importerVersion: Int

    @Relationship(inverse: \Folder.bookManifest)
    public var folder: Folder?

    init(
        contents: Data? = nil, resources: Data? = nil, sourceFormat: String? = nil, sourceHash: String? = nil,
        sourceFileName: String? = nil, importerVersion: Int
    ) {
        self.contents = contents
        self.resources = resources
        self.sourceFormat = sourceFormat
        self.sourceHash = sourceHash
        self.sourceFileName = sourceFileName
        self.importerVersion = importerVersion
    }
}

/// One item of a book's contents. A target names an entry and optionally an anchor in it.
public nonisolated struct BookContentsItem: Codable, Equatable, Sendable {
    public var label: String
    public var entryID: UUID?
    public var anchor: String?
    public var children: [BookContentsItem] = []

    init(label: String, entryID: UUID? = nil, anchor: String? = nil, children: [BookContentsItem] = []) {
        self.label = label
        self.entryID = entryID
        self.anchor = anchor
        self.children = children
    }
}

/// A resource of a book: a book-local ID, a media type and the hash that names its file.
nonisolated struct BookResourceRef: Codable, Equatable, Sendable {
    var id: String
    var mediaType: String
    var hash: String

    init(id: String, mediaType: String, hash: String) {
        self.id = id
        self.mediaType = mediaType
        self.hash = hash
    }
}
