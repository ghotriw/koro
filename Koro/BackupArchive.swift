import BookImport
import Foundation
import KoroLibrary
import ZIPFoundation

/// An unpacked backup that was read and checked: its versions, its manifest, the files it names, and its books whole. The
/// library is not touched, and an archive that fails a check is refused whole.
nonisolated struct BackupArchive: Sendable {
    /// Removed by who asked for the archive.
    let directory: URL
    let manifest: BackupManifest
    /// The data of the imported books, by folder.
    let books: [UUID: BookDataPayload]
    /// Where the files are: the archive may have a folder of its own at the top.
    private let root: URL

    static func refusal(_ what: String) -> NSError {
        NSError(
            domain: "Backup", code: 5,
            userInfo: [NSLocalizedDescriptionKey: "This backup cannot be restored: \(what) Nothing was changed."])
    }

    // MARK: - Reading

    /// Unpacks `archive` into a directory of its own and checks it. When it throws, nothing of it is left.
    @concurrent
    static func read(_ archive: URL) async throws -> BackupArchive {
        let fm = FileManager.default
        let directory = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        do {
            try fm.createDirectory(at: directory, withIntermediateDirectories: true)
            try fm.unzipItem(at: archive, to: directory)
            let items = try fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            let root = items.count == 1 && items[0].hasDirectoryPath ? items[0] : directory

            let file = root.appendingPathComponent("manifest.json")
            guard fm.fileExists(atPath: file.path) else {
                throw NSError(
                    domain: "Backup", code: 2, userInfo: [NSLocalizedDescriptionKey: "Manifest not found in archive"])
            }
            let manifest = try manifest(from: Data(contentsOf: file))
            try checkFiles(of: manifest, in: root)
            return BackupArchive(
                directory: directory, manifest: manifest, books: try checkedBooks(of: manifest, in: root), root: root)
        } catch {
            try? fm.removeItem(at: directory)
            throw error
        }
    }

    /// The versions are checked before anything else in the manifest is read.
    private static func manifest(from data: Data) throws -> BackupManifest {
        func invalid() -> NSError {
            NSError(domain: "Backup", code: 3, userInfo: [NSLocalizedDescriptionKey: "Invalid manifest format"])
        }
        guard let header = try? BackupManifest.header(of: data) else { throw invalid() }
        if let mismatch = header.versionMismatch {
            throw NSError(
                domain: "Backup", code: 4,
                userInfo: [
                    NSLocalizedDescriptionKey:
                        "This backup cannot be restored. \(mismatch.localizedDescription) Nothing was changed."
                ])
        }
        guard let manifest = try? JSONDecoder().decode(BackupManifest.self, from: data) else { throw invalid() }
        guard manifest.hasPlausibleVersions else { throw refusal("a record in it has an impossible version.") }
        guard manifest.hasUniqueIDs else { throw refusal("it names a record twice.") }
        return manifest
    }

    // MARK: - Checking

    /// Every file a record names is in the archive, and every entry has its text. A crafted name that leads out of the
    /// archive refuses it before anything is read.
    private static func checkFiles(of manifest: BackupManifest, in root: URL) throws {
        for (name, directory) in manifest.files {
            let file = try ImportArchive.file(name, in: root, folder: directory)
            guard FileManager.default.fileExists(atPath: file.path) else { throw refusal("a file is missing in it.") }
        }
        for entry in manifest.entries {
            guard let name = entry.documentFile else {
                guard entry.contentKind != .document, entry.textFile != nil else {
                    throw refusal("\"\(entry.title)\" has no text in it.")
                }
                continue
            }
            let file = try ImportArchive.file(name, in: root, folder: "documents")
            guard let hash = entry.documentHash, (try? FileHashing.sha256(url: file)) == hash else {
                throw refusal("a chapter document does not match its hash.")
            }
        }
    }

    /// The data of every book, checked with its files against their hashes. A book that lacks something, or a chapter its
    /// contents name, refuses the backup: a book is restored whole or not at all.
    private static func checkedBooks(of manifest: BackupManifest, in root: URL) throws -> [UUID: BookDataPayload] {
        var books: [UUID: BookDataPayload] = [:]
        for folder in manifest.folders {
            guard let hash = folder.bookDataHash else { continue }
            let id = folder.id.uuidString
            let file = try ImportArchive.file("\(id)/data.json", in: root, folder: "books")
            guard let data = try? Data(contentsOf: file),
                let payload = try? BookDataPayload.decode(data, expectedHash: hash), payload.resourceHashesAreFileNames
            else { throw refusal("the data of a book is missing or does not match its hash.") }
            for hash in Set(payload.resources.map(\.hash)) {
                let resource = try ImportArchive.file(hash, in: root, folder: "books/\(id)/resources")
                guard (try? FileHashing.sha256(url: resource)) == hash else {
                    throw refusal("a file of a book is missing or does not match its hash.")
                }
            }
            let chapters = Set(
                manifest.entries.filter { $0.folderId == folder.id && $0.contentKind == .document }.map(\.id))
            guard payload.chapterIDs.isSubset(of: chapters) else {
                throw refusal("a book lacks a chapter its contents name.")
            }
            books[folder.id] = payload
        }
        return books
    }

    // MARK: - Files

    func cover(of folder: BackupManifest.FolderItem) -> URL? { url(folder.coverFile, "covers") }
    func text(of entry: BackupManifest.EntryItem) -> URL? { url(entry.textFile, "texts") }
    func document(of entry: BackupManifest.EntryItem) -> URL? { url(entry.documentFile, "documents") }
    func timings(of entry: BackupManifest.EntryItem) -> URL? { url(entry.tokensFile, "tokens") }
    func audio(of entry: BackupManifest.EntryItem) -> URL? { url(entry.audioFile, "audio") }

    func resource(_ hash: String, of folderID: UUID) -> URL {
        root.appendingPathComponent("books/\(folderID.uuidString)/resources/\(hash)")
    }

    /// The file the book was made from.
    func bookSource(of folder: BackupManifest.FolderItem) -> URL? {
        let file = root.appendingPathComponent("books/\(folder.id.uuidString)/source")
        return folder.hasBookSource && FileManager.default.fileExists(atPath: file.path) ? file : nil
    }

    private func url(_ name: String?, _ directory: String) -> URL? {
        name.map { root.appendingPathComponent(directory).appendingPathComponent($0) }
    }
}
