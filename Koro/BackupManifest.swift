import Foundation
import KoroLibrary

/// The `manifest.json` of a backup: the records of the library and the names of their files in the archive.
nonisolated struct BackupManifest: Codable, Sendable {
    /// Every format the archive depends on.
    struct Header: Codable, Sendable {
        // Optional: a backup that does not declare a version matches none.
        var backupFormat: Int? = FormatVersions.backupFormat
        var documentSchema: Int? = FormatVersions.documentSchema
        var projection: Int? = FormatVersions.projection

        var versionMismatch: FormatVersions.Mismatch? {
            FormatVersions.backupMismatch(
                format: backupFormat, documentSchema: documentSchema, projection: projection)
        }
    }

    struct FolderItem: LibraryRecordItem {
        var record: FolderRecord
        /// In `covers`.
        var coverFile: String? = nil
        /// The record's cover had not come when the backup was made: `coverFile` is an earlier one or none.
        var awaitsCover = false
        /// The archive has the file an imported book was made from.
        var hasBookSource = false
    }

    struct EntryItem: LibraryRecordItem {
        var record: EntryRecord
        /// In `texts`: the text of a Markdown entry.
        var textFile: String? = nil
        /// In `documents`: the document of a chapter.
        var documentFile: String? = nil
        /// In `tokens`: the word timings, if there are any.
        var tokensFile: String? = nil
        /// In `audio`. Nil when the file was not here or was damaged; the record names the audio all the same.
        var audioFile: String? = nil
    }

    var header = Header()
    var folders: [FolderItem] = []
    var entries: [EntryItem] = []
    var notes: [NoteRecord] = []

    private struct HeaderOnly: Decodable { let header: Header? }

    /// Decoded before the rest, because a manifest of other versions may not decode at all. Without a header it declares
    /// no version.
    static func header(of data: Data) throws -> Header {
        try JSONDecoder().decode(HeaderOnly.self, from: data).header
            ?? Header(backupFormat: nil, documentSchema: nil, projection: nil)
    }

    /// Dates keep every bit (the default strategy): a restore compares them.
    func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(self)
    }

    /// An edit goes on from a record's version, and the other devices refuse one too great for that.
    var hasPlausibleVersions: Bool {
        let records: [any LibraryRecord] = folders + entries + notes
        return records.allSatisfy {
            SyncManifest.plausibleVersions.contains(Double($0.version))
                && SyncManifest.plausibleVersions.contains(Double($0.observedVersion))
        }
    }

    /// False for a manifest that was edited: nothing Koro writes names a record twice.
    var hasUniqueIDs: Bool {
        func isUnique(_ ids: [UUID]) -> Bool { Set(ids).count == ids.count }
        return isUnique(folders.map(\.id)) && isUnique(entries.map(\.id)) && isUnique(notes.map(\.id))
    }

    /// The files the records name, each with its directory in the archive.
    var files: [(name: String, directory: String)] {
        folders.compactMap { item in item.coverFile.map { ($0, "covers") } }
            + entries.flatMap { item in
                [
                    (item.textFile, "texts"), (item.documentFile, "documents"), (item.tokensFile, "tokens"),
                    (item.audioFile, "audio"),
                ].compactMap { name, directory in name.map { ($0, directory) } }
            }
    }
}
