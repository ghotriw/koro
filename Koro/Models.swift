import Foundation
import SwiftData

// MARK: - Versionable protocol

nonisolated protocol Versionable: AnyObject {
    var version: Int64 { get set }
    var observedVersion: Int64 { get set }
    var updatedAt: Date { get set }
}

extension Versionable {
    func markAsUpdated() {
        version = max(version, observedVersion) + 1
        updatedAt = .now
    }
}

// MARK: - Order

nonisolated protocol Orderable {
    var id: UUID { get }
    var createdAt: Date { get }
    var sortOrder: Int { get }
}

nonisolated extension Sequence where Element: Orderable {
    /// The order of every list and of playback. Two devices can give equal `sortOrder` values.
    func inLibraryOrder() -> [Element] {
        sorted { ($0.sortOrder, $0.createdAt, $0.id.uuidString) < ($1.sortOrder, $1.createdAt, $1.id.uuidString) }
    }
}

// MARK: - Folder

@Model
nonisolated final class Folder: Versionable, Orderable {
    @Attribute(.unique) var id: UUID
    var name: String
    var createdAt: Date
    var updatedAt: Date
    var sortOrder: Int = 0
    var coverImageName: String?
    var iconName: String = "folder.fill"

    // Sync fields
    var version: Int64 = 0
    var observedVersion: Int64 = 0
    var coverHash: String?

    // Dated fields: synced by their own date, whatever the record's version.
    /// nil means the default for the folder kind.
    var continuousPlayback: Bool?
    var continuousPlaybackUpdatedAt: Date?

    @Relationship(deleteRule: .cascade)
    var entries: [Entry] = []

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
    }

    /// The user's change. Dated after the stored date even when this clock is behind the device that set it, so
    /// the change is never silently ignored.
    func setContinuousPlayback(_ value: Bool, now: Date = .now) {
        mergeContinuousPlayback(value, updatedAt: dateOfChange(now, after: continuousPlaybackUpdatedAt))
    }

    /// Applies the choice made in the folder's properties. Writes only when it differs from what the folder does
    /// now (nil counts as off), so a new folder keeps nil unless the toggle is on. Returns whether it changed.
    @discardableResult
    func applyContinuousPlaybackChoice(_ value: Bool, now: Date = .now) -> Bool {
        guard value != (continuousPlayback ?? false) else { return false }
        setContinuousPlayback(value, now: now)
        return true
    }

    /// Takes another copy's setting if it was changed later. A copy without a date never set it.
    func mergeContinuousPlayback(_ value: Bool?, updatedAt date: Date?) {
        guard let date, date > (continuousPlaybackUpdatedAt ?? .distantPast) else { return }
        continuousPlayback = value
        continuousPlaybackUpdatedAt = date
    }
}

/// The date for the user's change of a dated field: `now`, or a millisecond after `stored` if that is later, so a
/// clock behind a peer's last change does not make the change vanish.
nonisolated func dateOfChange(_ now: Date, after stored: Date?) -> Date {
    max(now, (stored ?? .distantPast).addingTimeInterval(0.001))
}

// MARK: - Entry

@Model
nonisolated final class Entry: Versionable, Orderable {
    @Attribute(.unique) var id: UUID
    var title: String
    var body: String
    var createdAt: Date
    var updatedAt: Date
    var sortOrder: Int = 0
    var lastPosition: TimeInterval?
    var audioFileURL: URL?
    var importedAudio: Bool?

    var preservesAudioOnEdit: Bool {
        guard let audioFileURL else { return false }
        // Legacy imports used UUIDs, local Kokoro renders used numeric filenames.
        // Older backups and sync also used UUIDs, so preserve ambiguous recordings.
        return importedAudio ?? (UUID(uuidString: audioFileURL.deletingPathExtension().lastPathComponent) != nil)
    }
    var tokens: Data?

    // Sync fields
    var version: Int64 = 0
    var observedVersion: Int64 = 0
    var audioHash: String?
    var bodyHash: String?
    var fileSize: Int64?
    var lastPositionUpdatedAt: Date?

    // The position's place in the text and the audio its seconds belong to; see `ReadingPosition`.
    var textOffset: Int?
    var textOffsetUpdatedAt: Date?
    var lastPositionAudioHash: String?

    // Dated fields, as in `Folder`.
    /// When the entry was last finished; nil means not finished.
    var finishedAt: Date?
    var finishedUpdatedAt: Date?

    @Relationship(inverse: \Folder.entries)
    var folder: Folder?

    init(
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
    func markFinished(now: Date = .now) {
        let date = dateOfChange(now, after: finishedUpdatedAt)
        mergeFinished(at: date, updatedAt: date)
    }

    /// "Mark as unfinished": clears `finishedAt` by a date that wins over the stored one.
    func markUnfinished(now: Date = .now) {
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
nonisolated final class Tombstone {
    @Attribute(.unique) var id: UUID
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

nonisolated struct WordToken: Codable {
    let word: String
    let nsRange: NSRange
    let startTime: TimeInterval
    let endTime: TimeInterval
}

// MARK: - Note

/// A user-saved quote from an entry's text, optionally with a comment.
///
/// Linked to its entry by `entryId` (not a SwiftData relationship) so a note received via sync
/// can be stored before its entry has finished arriving. `rangeLocation`/`rangeLength` are offsets
/// in the *displayed* (Markdown-stripped) text — the same coordinate space as `WordToken.nsRange`.
/// `rangeLocation == NSNotFound` means the quote no longer exists in the entry text (body was edited).
@Model
nonisolated final class Note: Versionable {
    @Attribute(.unique) var id: UUID
    var entryId: UUID
    var quote: String
    var comment: String = ""
    var rangeLocation: Int
    var rangeLength: Int
    var createdAt: Date
    var updatedAt: Date

    // Sync fields
    var version: Int64 = 0
    var observedVersion: Int64 = 0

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

    var range: NSRange? {
        rangeLocation == NSNotFound ? nil : NSRange(location: rangeLocation, length: rangeLength)
    }

    /// Text placed on the clipboard: the quote, followed by the comment if there is one.
    var clipboardText: String {
        comment.isEmpty ? quote : "\(quote)\n\n\(comment)"
    }
}
