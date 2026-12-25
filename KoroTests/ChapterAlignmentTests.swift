import AudioProcessing
import BookImport
import Foundation
import KoroAlignment
import SwiftData
import Testing

@testable import Koro
@testable import KoroLibrary

/// Aligning a chapter to an audio file: its transcript is the chapter's own text, and the audio installs with that
/// text's identity. The alignment itself (eSpeak and DTW) is covered in the KoroAlignment and ForcedAlignment packages.
@MainActor
private struct Chapter {
    let context: ModelContext
    let storage = BookStorage(
        root: FileManager.default.temporaryDirectory.appending(path: "Books-\(UUID().uuidString)"))
    let entry: Entry

    init(_ text: String) async throws {
        context = try bookContext()
        var epub = TestEPUB()
        epub.chapter("one.xhtml", text)
        let url = try epub.write()
        defer { try? FileManager.default.removeItem(at: url) }
        let outcome = try await BookImportService.importBook(from: url, into: context, storage: storage)
        let id = outcome.folderID
        let folder = try #require(
            try context.fetch(FetchDescriptor<Folder>(predicate: #Predicate { $0.id == id })).first)
        entry = try #require(folder.entries.first)
    }

    func cleanUp() { try? FileManager.default.removeItem(at: storage.root) }

    /// A token per word of the chapter text, a second each, as alignment would produce.
    func tokens(speed: Double = 1) throws -> Data {
        let transcript = try AlignmentTranscript.prepare(renderedText: entry.projection.text)
        let text = entry.projection.text as NSString
        return try JSONEncoder().encode(
            transcript.displayWordRanges.enumerated().map { index, range in
                WordToken(
                    word: text.substring(with: range), nsRange: range, startTime: Double(index) * speed,
                    endTime: Double(index + 1) * speed)
            })
    }

    func install(_ audio: String, hash: String, speed: Double = 1, at destination: URL) throws {
        let staged = URL.temporaryDirectory.appending(path: "\(UUID().uuidString).m4a")
        try Data(audio.utf8).write(to: staged)
        try AudioLibrary.install(
            staged, as: destination, in: entry, tokens: try tokens(speed: speed),
            timingsIdentity: entry.projection.identity,
            hash: hash
        ) { _ in }
    }
}

@MainActor
@Suite struct ChapterAlignmentTests {
    @Test func chapterWordRangesAreUTF16CoordinatesOfTheChapterText() async throws {
        let chapter = try await Chapter("<p>Привіт, **світе** 😀 world!</p><p>Друга частина.</p>")
        defer { chapter.cleanUp() }
        let text = chapter.entry.projection.text
        let ns = text as NSString
        let transcript = try AlignmentTranscript.prepare(renderedText: text)

        #expect(transcript.displayText == text)
        // Literal asterisks are text in a chapter, not Markdown.
        let words = transcript.displayWordRanges.map { ns.substring(with: $0) }
        #expect(words == ["Привіт", "світе", "world", "Друга", "частина"])
        // The emoji is two UTF-16 units: "world" starts after it, at 21, not at 20.
        #expect(transcript.displayWordRanges[2] == NSRange(location: 21, length: 5))
        #expect(transcript.displayWordRanges[3] == ns.range(of: "Друга"))
        #expect(transcript.displayWordRanges[4] == ns.range(of: "частина"))
    }

    @Test func aChapterIsPreparedFromItsTextAndNeverAsksToReplaceIt() async throws {
        let chapter = try await Chapter("<p>Hello 😀 world.</p>")
        defer { chapter.cleanUp() }
        let projection = chapter.entry.projection

        // preserveText would refuse Markdown that changes; a chapter has none to change.
        let prepared = try AlignmentBookCreationService.prepareText(
            markdown: "", chapter: projection, preserveText: true)

        #expect(prepared.body == nil)
        #expect(prepared.projection == projection)
        #expect(prepared.transcript.displayText == projection.text)
    }

    @Test func markdownThatWouldChangeStillAsksToBeReplaced() throws {
        let markdown = "{title: \"T\"}\n\nHello **world**."
        #expect(throws: AlignmentBookCreationService.TextReplacementRequired.self) {
            try AlignmentBookCreationService.prepareText(markdown: markdown, chapter: nil, preserveText: true)
        }
        let prepared = try AlignmentBookCreationService.prepareText(
            markdown: markdown, chapter: nil, preserveText: false)
        #expect(prepared.body == "Hello **world**.")
        #expect(prepared.projection.text == prepared.transcript.displayText)
    }

    @Test func aChapterThatChangedDuringAlignmentIsRefused() async throws {
        let chapter = try await Chapter("<p>One two three.</p>")
        defer { chapter.cleanUp() }
        let entry = chapter.entry

        try AlignmentBookCreationService.requireUnchanged(
            entry, markdown: "", chapter: entry.projection, audio: nil, in: chapter.context)

        // Timings made for another text of the chapter.
        let stale = TextProjection.plain("One two four.")
        #expect(throws: BookAlignmentError.self) {
            try AlignmentBookCreationService.requireUnchanged(
                entry, markdown: "", chapter: stale, audio: nil, in: chapter.context)
        }
        // Audio that arrived meanwhile is not overwritten either.
        entry.audioFileName = "x.m4a"
        #expect(throws: BookAlignmentError.self) {
            try AlignmentBookCreationService.requireUnchanged(
                entry, markdown: "", chapter: entry.projection, audio: nil, in: chapter.context)
        }
    }

    @Test func installingAlignedAudioMakesTheChapterTimingsCurrentWithoutTouchingItsBody() async throws {
        let chapter = try await Chapter("<p>One two three.</p>")
        defer { chapter.cleanUp() }
        let destination = LibraryFiles.current.documents.appending(path: "\(UUID().uuidString).m4a")
        defer { try? FileManager.default.removeItem(at: destination) }
        let entry = chapter.entry

        try chapter.install("a", hash: "A", at: destination)

        #expect(entry.body.isEmpty)
        #expect(entry.contentKind == .document)
        #expect(entry.timingsAreCurrent)
        #expect(entry.tokensTextHash == entry.projection.textHash)
        #expect(entry.tokensAudioHash == "A")
        #expect(entry.words.count == 3)
    }

    @Test func realigningAnEntryWithAudioIsAllowedWhileItsAudioIsUnchanged() async throws {
        let chapter = try await Chapter("<p>One two three.</p>")
        defer { chapter.cleanUp() }
        let entry = chapter.entry
        let destination = LibraryFiles.current.documents.appending(path: "\(UUID().uuidString).m4a")
        defer { try? FileManager.default.removeItem(at: destination) }
        try chapter.install("a", hash: "A", at: destination)
        let before = AudioLibrary.CurrentAudio(of: entry)
        #expect(before?.hash == "A")

        try AlignmentBookCreationService.requireUnchanged(
            entry, markdown: "", chapter: entry.projection, audio: before, in: chapter.context)

        // Realigned, regenerated or synced meanwhile: the result would overwrite newer audio.
        try chapter.install(
            "b", hash: "B", at: LibraryFiles.current.documents.appending(path: "\(UUID().uuidString).m4a"))
        #expect(throws: BookAlignmentError.self) {
            try AlignmentBookCreationService.requireUnchanged(
                entry, markdown: "", chapter: entry.projection, audio: before, in: chapter.context)
        }
        // Removed meanwhile.
        AudioLibrary.removeAudio(from: entry)
        #expect(throws: BookAlignmentError.self) {
            try AlignmentBookCreationService.requireUnchanged(
                entry, markdown: "", chapter: entry.projection, audio: before, in: chapter.context)
        }
    }

    @Test func installingTheSameAudioAgainKeepsTheSecondsAndLeavesNoOldFile() async throws {
        let chapter = try await Chapter("<p>One two three four.</p>")
        defer { chapter.cleanUp() }
        let entry = chapter.entry
        let first = LibraryFiles.current.documents.appending(path: "\(UUID().uuidString).m4a")
        let second = LibraryFiles.current.documents.appending(path: "\(UUID().uuidString).m4a")
        defer { [first, second].forEach { try? FileManager.default.removeItem(at: $0) } }
        try chapter.install("a", hash: "A", at: first)
        entry.recordPosition(seconds: 2.5, duration: nil, at: Date(timeIntervalSince1970: 100))
        let before = try #require(entry.lastPosition)

        // As the service does: a new file name, the old file replaced.
        try chapter.install("a", hash: "A", at: second)

        #expect(entry.lastPosition == before)
        #expect(entry.timingsAreCurrent)
        #expect(entry.audioFileURL?.lastPathComponent == second.lastPathComponent)
        #expect(!FileManager.default.fileExists(atPath: first.path))
        #expect(FileManager.default.fileExists(atPath: second.path))
    }

    @Test func otherAudioCarriesThePlaceThroughTheTextOffset() async throws {
        let chapter = try await Chapter("<p>One two three four.</p>")
        defer { chapter.cleanUp() }
        let entry = chapter.entry
        let first = LibraryFiles.current.documents.appending(path: "\(UUID().uuidString).m4a")
        let second = LibraryFiles.current.documents.appending(path: "\(UUID().uuidString).m4a")
        defer { [first, second].forEach { try? FileManager.default.removeItem(at: $0) } }
        try chapter.install("a", hash: "A", at: first)
        // In "three", which spans 2 to 3 seconds.
        entry.recordPosition(seconds: 2.5, duration: nil, at: Date(timeIntervalSince1970: 100))

        // The same words at half the pace.
        try chapter.install("b", hash: "B", speed: 2, at: second)

        #expect(entry.textOffset != nil)
        let seconds = try #require(entry.lastPosition)
        #expect((4..<6).contains(seconds))
        #expect(entry.timingsAreCurrent)
        #expect(!FileManager.default.fileExists(atPath: first.path))
    }
}

@MainActor
@Test func alignmentKeepsSeparateBitratesWhenSwitchingCodecs() throws {
    let name = UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: name))
    defer { defaults.removePersistentDomain(forName: name) }
    typealias Key = AlignmentPreferences.Key
    #expect(AlignmentPreferences.current(in: defaults) == .init(codec: .aac, kbps: 64, stereo: false))
    defaults.set(96, forKey: Key.aac)
    defaults.set("Opus", forKey: Key.codec)
    #expect(AlignmentPreferences.current(in: defaults).kbps == 32)
    defaults.set(48, forKey: Key.opus)
    defaults.set(true, forKey: Key.stereo)
    defaults.set("AAC", forKey: Key.codec)
    #expect(AlignmentPreferences.current(in: defaults) == .init(codec: .aac, kbps: 96, stereo: true))
    defaults.set("Opus", forKey: Key.codec)
    #expect(AlignmentPreferences.current(in: defaults) == .init(codec: .opus, kbps: 48, stereo: true))
}

@MainActor
@Test func receivedAudioKeepsItsContainerWithoutAFileExtension() throws {
    let id = UUID()
    let directory = URL.temporaryDirectory
    let file = directory.appending(path: id.uuidString)
    defer { try? FileManager.default.removeItem(at: file) }
    for (header, ext) in [("caff", "caf"), ("\0\0\0 ftyp", "m4a")] {
        try Data(header.utf8).write(to: file)
        let destination = try SyncEngine.audioDestination(for: file, id: id, hash: "h", in: directory)
        #expect(destination.lastPathComponent == "\(id.uuidString)-h.\(ext)")
    }
}

/// Audio of a sync that was never saved is swept at launch; everything else in the folder may be the user's.
@MainActor
@Test func onlyReceivedAudioThatNoEntryNamesIsSwept() throws {
    let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let context = ModelContext(
        try ModelContainer(
            for: Schema(LibrarySchema.models), configurations: ModelConfiguration(isStoredInMemoryOnly: true)))
    let entry = Entry(title: "Entry", body: "body")
    let source = directory.appending(path: "source")
    try Data("audio".utf8).write(to: source)
    func received(_ audio: String) throws -> URL {
        try SyncEngine.audioDestination(
            for: source, id: entry.id, hash: FileHashing.sha256(string: audio), in: directory)
    }
    let (named, left) = (try received("named"), try received("left"))
    let others = ["\(UUID().uuidString).m4a", "tts-\(entry.id.uuidString)-\(UUID().uuidString).m4a", "My notes.m4a"]
        .map { directory.appending(path: $0) }
    for file in [named, left] + others { try Data("audio".utf8).write(to: file) }
    entry.audioFileName = named.lastPathComponent
    context.insert(entry)
    try context.save()

    SyncEngine.sweepUnnamedAudio(in: context, directory: directory)

    #expect(!FileManager.default.fileExists(atPath: left.path))
    for file in [named, source] + others { #expect(FileManager.default.fileExists(atPath: file.path)) }
}
