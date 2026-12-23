import Foundation

/// The library a sync folder holds: `library.json`, written once by the device that created it. It keeps a device from
/// joining another library after its folder is picked again.
nonisolated struct SyncLibrary: Codable, Equatable {
    let libraryID: UUID
    let createdAt: Date
}

/// What a device publishes about its library: `devices/<device ID>.json`. Only that device writes it.
nonisolated struct DeviceManifest: Codable {
    let header: Header
    let manifest: SyncManifest
    /// Objects this device needs and found damaged in the folder. A device that has their contents puts them there again:
    /// it would not notice on its own, since it never reads what it already has.
    var damagedObjects: [String] = []

    /// Decoded before the rest, because a manifest of other versions may not decode at all.
    struct Header: Codable, Equatable {
        let libraryID: UUID
        let deviceID: UUID
        let deviceName: String
        /// Grows with every publication that changes something.
        let generation: UInt64
        let publishedAt: Date
        // Optional: a manifest that does not declare a version matches none.
        var syncProtocol: Int? = FormatVersions.syncProtocol
        var documentSchema: Int? = FormatVersions.documentSchema
        var projection: Int? = FormatVersions.projection

        var versionMismatch: FormatVersions.Mismatch? {
            var mismatch = FormatVersions.syncMismatch(
                protocol: syncProtocol, documentSchema: documentSchema, projection: projection)
            mismatch?.source = "“\(deviceName)”"
            return mismatch
        }

        /// Whether a newer version of the app wrote it.
        var isOfNewerVersion: Bool {
            (syncProtocol ?? 0) > FormatVersions.syncProtocol || (documentSchema ?? 0) > FormatVersions.documentSchema
                || (projection ?? 0) > FormatVersions.projection
        }
    }

    private struct HeaderOnly: Decodable { let header: Header }

    /// The whole manifest, or nil when it is damaged.
    static func decoded(from data: Data) -> DeviceManifest? {
        guard let manifest = try? JSONDecoder().decode(DeviceManifest.self, from: data), manifest.manifest.hasUniqueIDs
        else { return nil }
        return manifest
    }

    static func header(of data: Data) throws -> Header {
        try JSONDecoder().decode(HeaderOnly.self, from: data).header
    }

    /// Dates keep every bit (the default strategy): merging compares them for equality.
    func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return try encoder.encode(self)
    }
}

/// A record that a merge takes or leaves whole.
nonisolated protocol SyncRecord {
    var id: UUID { get }
    var version: Int64 { get }
    var updatedAt: Date { get }
    /// What decides between records of the same version and date, in the order `SyncEngine.winner` compares it.
    var compared: [String] { get }
}

nonisolated extension SyncManifest.FolderRecord: SyncRecord {
    var compared: [String] {
        [name, iconName, "\(sortOrder)", kind.rawValue, language ?? "", folderDescription ?? ""]
    }
}

nonisolated extension SyncManifest.EntryRecord: SyncRecord {
    var compared: [String] { [title, "\(sortOrder)", folderId?.uuidString ?? "", bodyHash ?? ""] }
}

nonisolated extension SyncManifest.NoteRecord: SyncRecord {
    var compared: [String] { [entryId.uuidString, quote, comment] }
}

/// Why this device cannot read what it published last. Nothing is synced then: publishing would replace the file, and it
/// can be the only one that names records of a library that was lost.
nonisolated enum OwnManifestProblem: LocalizedError, Equatable {
    case damaged
    case otherVersion(FormatVersions.Mismatch, isNewer: Bool)

    /// Whether the user may have it replaced. What a newer version of the app wrote waits for the update.
    var isReplaceable: Bool {
        if case .otherVersion(_, isNewer: true) = self { false } else { true }
    }

    var errorDescription: String? {
        switch self {
        case .damaged: "This device's record in the sync folder is damaged. Nothing was synced."
        case .otherVersion(let mismatch, isNewer: true):
            mismatch.localizedDescription + " Update Koro on this device. Nothing was synced."
        case .otherVersion(let mismatch, isNewer: false):
            mismatch.localizedDescription + " This device's record is of an older version. Nothing was synced."
        }
    }
}

nonisolated extension SyncManifest {
    /// The records and deletions of this one that a merge into `other` would take, by the merge's own rules.
    func news(for other: SyncManifest) -> SyncManifest {
        let deleted = Dictionary(other.tombstones.map { ($0.id, $0.version) }, uniquingKeysWith: max)
        func news<Record: SyncRecord>(_ records: [Record], _ known: [Record]) -> [Record] {
            let known = Dictionary(known.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            return records.filter { record in
                guard let mine = known[record.id] else { return deleted[record.id].map { record.version > $0 } ?? true }
                return SyncEngine.winner(
                    remote: (record.version, record.updatedAt), local: (mine.version, mine.updatedAt),
                    contents: { (record.compared, mine.compared) }) == .remote
            }
        }
        let folders = news(self.folders, other.folders)
        let books = Set((folders + other.folders).map(\.id))
        // A chapter comes and goes with its book.
        let entries = news(self.entries, other.entries).filter {
            $0.contentKind != .document || $0.folderId.map(books.contains) == true
        }
        // The notes of a deleted entry go without tombstones of their own.
        let owners = Set((entries + other.entries).map(\.id))
        let notes = news(self.notes ?? [], other.notes ?? []).filter { owners.contains($0.entryId) }
        var live: [UUID: Int64] = [:]
        for record in other.folders { live[record.id] = record.version }
        for record in other.entries { live[record.id] = record.version }
        for record in other.notes ?? [] { live[record.id] = record.version }
        let gone = Set(self.tombstones.map(\.id))
        let chapters = Set(
            other.entries.filter { $0.contentKind == .document && $0.folderId.map(gone.contains) != true }.map(\.id))
        let tombstones = self.tombstones.filter { tombstone in
            if chapters.contains(tombstone.id) { return false }
            if let version = live[tombstone.id] { return tombstone.version >= version }
            return deleted[tombstone.id].map { tombstone.version > $0 } ?? true
        }
        return SyncManifest(folders: folders, entries: entries, tombstones: tombstones, notes: notes)
    }

    /// Whether a merge into `other` would take a record or a deletion of this one.
    func isAhead(of other: SyncManifest) -> Bool {
        let news = news(for: other)
        return !news.folders.isEmpty || !news.entries.isEmpty || !news.tombstones.isEmpty
            || news.notes?.isEmpty == false
    }

    /// Whether a field with a date of its own is later here than in `other`: such a change moves no version.
    func hasLaterFields(than other: SyncManifest) -> Bool {
        func isLater(_ mine: [Date?], _ theirs: [Date?]) -> Bool {
            zip(mine, theirs).contains { ($0 ?? .distantPast) > ($1 ?? .distantPast) }
        }
        func dates(_ record: FolderRecord) -> [Date?] {
            [
                record.continuousPlaybackUpdatedAt, record.lastEntryUpdatedAt, record.readingPlace?.updatedAt,
                record.speechSettings?.updatedAt,
            ]
        }
        func dates(_ record: EntryRecord) -> [Date?] {
            [
                record.audioSourceUpdatedAt, record.lastPositionUpdatedAt, record.textOffsetUpdatedAt,
                record.finishedUpdatedAt,
            ]
        }
        let folders = Dictionary(other.folders.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let entries = Dictionary(other.entries.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return self.folders.contains { mine in folders[mine.id].map { isLater(dates(mine), dates($0)) } == true }
            || self.entries.contains { mine in entries[mine.id].map { isLater(dates(mine), dates($0)) } == true }
    }

    /// Keeps what this device published before (`previous`) and `library`, its library now, has not taken: records whose
    /// files have not come, and deletions of what a screen shows. No other manifest may say it. Returns how much that is.
    mutating func keep(_ previous: SyncManifest, notTakenBy library: SyncManifest) -> Int {
        let news = previous.news(for: library)
        func taking<Record: SyncRecord>(_ news: [Record], into records: [Record]) -> [Record] {
            let ids = Set(news.map(\.id))
            return records.filter { !ids.contains($0.id) } + news
        }
        folders = taking(news.folders, into: folders)
        entries = taking(news.entries, into: entries)
        notes = taking(news.notes ?? [], into: notes ?? [])
        let live = Set(news.folders.map(\.id) + news.entries.map(\.id) + (news.notes ?? []).map(\.id))
        let deleted = Set(news.tombstones.map(\.id))
        tombstones = tombstones.filter { !live.contains($0.id) && !deleted.contains($0.id) } + news.tombstones
        folders.removeAll { deleted.contains($0.id) }
        entries.removeAll { deleted.contains($0.id) }
        notes?.removeAll { deleted.contains($0.id) || deleted.contains($0.entryId) }
        // A reading place is taken with its chapter, so it waits as long as the chapter does.
        let waiting = Set(news.entries.map(\.id))
        let places = Dictionary(
            previous.folders.map { ($0.id, $0.readingPlace) }, uniquingKeysWith: { first, _ in first })
        var count = live.count + deleted.count
        for index in folders.indices {
            guard let place = places[folders[index].id] ?? nil, waiting.contains(place.entryID),
                place.updatedAt > (folders[index].readingPlace?.updatedAt ?? .distantPast)
            else { continue }
            folders[index].readingPlace = place
            count += 1
        }
        return count
    }

    /// False for a file that was damaged or edited: nothing Koro writes names a record twice.
    var hasUniqueIDs: Bool {
        func isUnique(_ ids: [UUID]) -> Bool { Set(ids).count == ids.count }
        return isUnique(folders.map(\.id)) && isUnique(entries.map(\.id)) && isUnique(tombstones.map(\.id))
            && isUnique((notes ?? []).map(\.id))
    }

    /// The same records in the order of their ids: the store returns them in any order, and an unchanged library must
    /// give an unchanged manifest.
    var canonical: SyncManifest {
        SyncManifest(
            folders: folders.sorted { $0.id.uuidString < $1.id.uuidString },
            entries: entries.sorted { $0.id.uuidString < $1.id.uuidString },
            tombstones: tombstones.sorted { $0.id.uuidString < $1.id.uuidString },
            notes: notes?.sorted { $0.id.uuidString < $1.id.uuidString })
    }

    /// Whether both say the same about the library, in whatever order.
    func hasSameContent(as other: SyncManifest) throws -> Bool {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return try encoder.encode(canonical) == encoder.encode(other.canonical)
    }
}
