import BookImport
import Foundation
import SwiftData
import ZIPFoundation

/// A chapter shared as a ZIP: its text and, when it has audio, the file with the word timings. The manifest names the
/// text, the audio and the timings by their hashes, so audio never comes in without the timings of its text.
public enum ChapterArchive {
    public nonisolated struct Failure: LocalizedError {
        public var message: String
        public var errorDescription: String? { message }
    }

    public nonisolated struct Manifest: Codable {
        public var version = 1
        public var title: String
        public var textFilename: String
        /// The text is a book chapter's, not Markdown: what looks like Markdown in it is text.
        var textIsPlain: Bool
        public var audio: Audio?

        public struct Audio: Codable {
            public var filename: String
            public var hash: String
            var tokensFilename: String
            public var tokensHash: String
            public var projectionVersion: Int
            public var textHash: String
        }
    }

    // MARK: - Writing

    /// Writes the chapter's files and manifest into `directory`.
    public static func write(_ entry: Entry, named name: String, to directory: URL) throws {
        let isPlain = entry.contentKind == .document
        let content = isPlain ? entry.projection.text : entry.body
        // The timings are those of the text of the entry the archive becomes.
        let text = MarkdownProjection.make(body: isPlain ? markdown(showing: content) : content)
        var manifest = Manifest(title: entry.title, textFilename: "\(name).txt", textIsPlain: isPlain)
        try Data(content.utf8).write(to: directory.appending(path: manifest.textFilename))

        if let hash = entry.audioHash, let file = AudioLibrary.existingFile(for: entry) {
            guard let tokens = entry.textIdentity == text.identity ? entry.tokens : entry.timings(carriedTo: text)
            else { throw AudioLibrary.UnusableTimings.noWords }
            let audio = Manifest.Audio(
                filename: "\(name).\(file.pathExtension)", hash: hash, tokensFilename: "\(name)_tokens.json",
                tokensHash: FileHashing.sha256(data: tokens), projectionVersion: text.identity.version,
                textHash: text.identity.hash)
            try FileManager.default.copyItem(at: file, to: directory.appending(path: audio.filename))
            try tokens.write(to: directory.appending(path: audio.tokensFilename))
            manifest.audio = audio
        }
        try JSONEncoder().encode(manifest).write(to: directory.appending(path: "manifest.json"))
    }

    /// A Markdown body shown as exactly `text`: `text` itself when nothing in it is read as Markdown.
    public nonisolated static func markdown(showing text: String) -> String {
        if MarkdownProjection.make(body: text).text == text { return text }
        // An address is made a link without any marks, and a link keeps backslashes as they are: ":", "@" and "www." are
        // escaped so that none is recognized.
        return text.reduce(into: "") { result, character in
            if "\\`*_[]<>&~!^:@".contains(character) { result.append("\\") }
            result.append(character)
        }.replacing("www.", with: "www\\.")
    }

    // MARK: - Reading

    /// The chapter of an archive, checked and ready to be added.
    public nonisolated struct Contents: Sendable {
        public var title: String
        public var body: String
        public var audio: Audio?

        public struct Audio: Sendable {
            /// In the unpacked archive.
            public var file: URL
            public var tokens: Data
            public var hash: String
        }
    }

    /// Unpacks and checks the ZIP off the main actor and adds its chapter to the folder. Nothing is added when the task is
    /// cancelled or the folder is deleted meanwhile.
    /// - Parameter unpack: tests change the library while it runs.
    public static func add(
        _ archive: URL, toFolder id: UUID, context: ModelContext,
        unpack: (_ archive: URL, _ directory: URL) async throws -> Contents = unpack
    ) async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let contents = try await unpack(archive, directory)
        try Task.checkCancellation()
        let folders = try context.fetch(FetchDescriptor<Folder>(predicate: #Predicate { $0.id == id }))
        guard let folder = folders.first(where: { !$0.isDeleted }) else {
            throw Failure(message: "The folder was deleted, so nothing was added.")
        }
        guard !folder.protectsStructure else {
            throw Failure(message: "An imported book keeps its chapters as they are, so nothing was added.")
        }
        try add(contents, to: folder, context: context)
    }

    /// Unpacks `archive` into `directory`, which it makes, and checks the chapter.
    @concurrent
    public nonisolated static func unpack(_ archive: URL, into directory: URL) async throws -> Contents {
        let scoped = archive.startAccessingSecurityScopedResource()
        defer { if scoped { archive.stopAccessingSecurityScopedResource() } }
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        try fm.unzipItem(at: archive, to: directory)
        // The ZIP may have a top-level folder, as those made by Koro do, or the files directly.
        let items = try fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        return try read(from: items.count == 1 && items[0].hasDirectoryPath ? items[0] : directory)
    }

    /// Reads the chapter of an unpacked archive and checks everything: one whose audio lacks timings of its text is
    /// refused.
    public nonisolated static func read(from directory: URL) throws -> Contents {
        let manifestURL = directory.appending(path: "manifest.json")
        guard FileManager.default.fileExists(atPath: manifestURL.path) else {
            throw Failure(message: "Manifest not found in archive")
        }
        guard let manifest = try? JSONDecoder().decode(Manifest.self, from: Data(contentsOf: manifestURL)) else {
            throw Failure(message: "This archive was not made by this version of Koro.")
        }
        let content = try String(
            contentsOf: ImportArchive.file(manifest.textFilename, in: directory), encoding: .utf8)
        let body = manifest.textIsPlain ? markdown(showing: content) : content
        return Contents(
            title: manifest.title, body: body,
            audio: try manifest.audio.map { try checked($0, body: body, in: directory) })
    }

    /// Adds the chapter to `folder`, stored whole or not at all. Its audio is moved out of the unpacked archive.
    @discardableResult
    public static func add(_ contents: Contents, to folder: Folder, context: ModelContext) throws -> Entry {
        try LibraryTransaction.run(in: context) { transaction in
            let entry = Entry(
                title: contents.title, body: contents.body,
                sortOrder: (folder.entries.map(\.sortOrder).max() ?? -1) + 1)
            entry.recordBodyIdentity()
            context.insert(entry)
            entry.folder = folder
            if let audio = contents.audio {
                let destination = LibraryFiles.current.audio.appending(
                    path: "\(UUID().uuidString).\(audio.file.pathExtension)")
                try AudioLibrary.install(
                    audio.file, as: destination, in: entry, tokens: audio.tokens, timingsIdentity: entry.textIdentity,
                    hash: audio.hash, within: transaction
                ) { $0.audioOrigin = .userFile(name: audio.file.lastPathComponent) }
            }
            return entry
        }
    }

    private nonisolated static func checked(_ audio: Manifest.Audio, body: String, in directory: URL) throws
        -> Contents.Audio
    {
        let file = try ImportArchive.file(audio.filename, in: directory)
        let tokensFile = try ImportArchive.file(audio.tokensFilename, in: directory)
        do {
            let tokens = try Data(contentsOf: tokensFile)
            guard try FileHashing.sha256(url: file) == audio.hash, FileHashing.sha256(data: tokens) == audio.tokensHash
            else { throw AudioLibrary.UnusableTimings.noWords }
            try AudioLibrary.requireUsable(
                tokens, identity: TextIdentity(version: audio.projectionVersion, hash: audio.textHash),
                for: AudioLibrary.TimedText(MarkdownProjection.make(body: body)))
            return Contents.Audio(file: file, tokens: tokens, hash: audio.hash)
        } catch {
            throw Failure(
                message: "The audio in this archive has no word timings that fit its text, so nothing was added. "
                    + "Add a new entry from the audio file and the text instead.")
        }
    }
}
