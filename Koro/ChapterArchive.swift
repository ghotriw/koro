import BookImport
import Foundation
import SwiftData

/// A chapter shared as a ZIP: its text and, when it has audio, the file with the word timings. The manifest names the
/// text, the audio and the timings by their hashes, so audio never comes in without the timings of its text.
enum ChapterArchive {
    struct Failure: LocalizedError {
        var message: String
        var errorDescription: String? { message }
    }

    nonisolated struct Manifest: Codable {
        var version = 1
        var title: String
        var textFilename: String
        var audio: Audio?

        struct Audio: Codable {
            var filename: String
            var hash: String
            var tokensFilename: String
            var tokensHash: String
            var projectionVersion: Int
            var textHash: String
        }
    }

    // MARK: - Writing

    /// Writes the chapter's files and manifest into `directory`.
    static func write(_ entry: Entry, named name: String, to directory: URL) throws {
        // An archive holds Markdown; the text of a book's chapter becomes such a body.
        let body = entry.contentKind == .document ? entry.projection.text : entry.body
        let text = MarkdownProjection.make(body: body)
        var manifest = Manifest(title: entry.title, textFilename: "\(name).txt")
        try Data(body.utf8).write(to: directory.appending(path: manifest.textFilename))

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

    // MARK: - Reading

    /// Adds the chapter of an unpacked archive to `folder`. Everything is checked first: an archive whose audio lacks
    /// timings of its text is refused and adds nothing.
    @discardableResult
    static func read(from directory: URL, into folder: Folder, context: ModelContext) throws -> Entry {
        let manifestURL = directory.appending(path: "manifest.json")
        guard FileManager.default.fileExists(atPath: manifestURL.path) else {
            throw Failure(message: "Manifest not found in archive")
        }
        guard let manifest = try? JSONDecoder().decode(Manifest.self, from: Data(contentsOf: manifestURL)) else {
            throw Failure(message: "This archive was not made by this version of Koro.")
        }
        let body = try String(
            contentsOf: ImportArchive.file(manifest.textFilename, in: directory), encoding: .utf8)
        let audio = try manifest.audio.map { try checked($0, body: body, in: directory) }

        let entry = Entry(
            title: manifest.title, body: body, sortOrder: (folder.entries.map(\.sortOrder).max() ?? -1) + 1)
        entry.recordBodyIdentity()
        if let audio {
            let destination = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
                .appending(path: "\(UUID().uuidString).\(audio.file.pathExtension)")
            try AudioLibrary.install(
                audio.file, as: destination, in: entry, tokens: audio.tokens, timingsIdentity: entry.textIdentity,
                hash: audio.hash
            ) { $0.audioOrigin = .userFile(name: audio.file.lastPathComponent) }
        }
        entry.folder = folder
        context.insert(entry)
        return entry
    }

    private static func checked(_ audio: Manifest.Audio, body: String, in directory: URL) throws
        -> (file: URL, tokens: Data, hash: String)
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
            return (file, tokens, audio.hash)
        } catch {
            throw Failure(
                message: "The audio in this archive has no word timings that fit its text, so nothing was added. "
                    + "Add a new entry from the audio file and the text instead.")
        }
    }
}
