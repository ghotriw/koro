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
        /// The text is a book chapter's, not Markdown: what looks like Markdown in it is text.
        var textIsPlain: Bool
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
    static func markdown(showing text: String) -> String {
        if MarkdownProjection.make(body: text).text == text { return text }
        // An address is made a link without any marks, and a link keeps backslashes as they are: ":", "@" and "www." are
        // escaped so that none is recognized.
        return text.reduce(into: "") { result, character in
            if "\\`*_[]<>&~!^:@".contains(character) { result.append("\\") }
            result.append(character)
        }.replacing("www.", with: "www\\.")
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
        let content = try String(
            contentsOf: ImportArchive.file(manifest.textFilename, in: directory), encoding: .utf8)
        let body = manifest.textIsPlain ? markdown(showing: content) : content
        let audio = try manifest.audio.map { try checked($0, body: body, in: directory) }

        return try LibraryTransaction.run(in: context) { transaction in
            let entry = Entry(
                title: manifest.title, body: body, sortOrder: (folder.entries.map(\.sortOrder).max() ?? -1) + 1)
            entry.recordBodyIdentity()
            context.insert(entry)
            entry.folder = folder
            if let audio {
                let destination = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
                    .appending(path: "\(UUID().uuidString).\(audio.file.pathExtension)")
                try AudioLibrary.install(
                    audio.file, as: destination, in: entry, tokens: audio.tokens, timingsIdentity: entry.textIdentity,
                    hash: audio.hash, within: transaction
                ) { $0.audioOrigin = .userFile(name: audio.file.lastPathComponent) }
            }
            return entry
        }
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
