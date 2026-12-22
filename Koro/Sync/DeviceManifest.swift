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
    }

    private struct HeaderOnly: Decodable { let header: Header }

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

nonisolated extension SyncManifest {
    /// Whether this one has a record that `other` lacks or has in an older version, and did not delete.
    func isAhead(of other: SyncManifest) -> Bool {
        var known: [UUID: Int64] = [:]
        func add(_ id: UUID, _ version: Int64) { known[id] = max(version, known[id] ?? version) }
        for record in other.folders { add(record.id, record.version) }
        for record in other.entries { add(record.id, record.version) }
        for record in other.notes ?? [] { add(record.id, record.version) }
        for record in other.tombstones { add(record.id, record.version) }
        func isNews(_ id: UUID, _ version: Int64) -> Bool { known[id].map { version > $0 } ?? true }
        // The notes of a deleted entry go without tombstones of their own.
        let entries = Set(other.entries.map(\.id))
        return folders.contains { isNews($0.id, $0.version) } || self.entries.contains { isNews($0.id, $0.version) }
            || tombstones.contains { isNews($0.id, $0.version) }
            || (notes ?? []).contains { entries.contains($0.entryId) && isNews($0.id, $0.version) }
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
