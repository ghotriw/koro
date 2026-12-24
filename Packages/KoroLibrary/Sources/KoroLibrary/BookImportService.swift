import BookImport
import Foundation
import SwiftData

#if os(macOS)
    import AppKit
#else
    import UIKit
#endif

/// How far an import has come, for the progress shown while it runs.
public nonisolated struct BookImportProgress: Equatable, Sendable {
    public var message: String
    /// 0 to 1.
    public var fraction: Double

    public init(message: String, fraction: Double) {
        self.message = message
        self.fraction = fraction
    }
}

/// What an import produced, for the report shown afterwards.
public nonisolated struct BookImportOutcome: Sendable {
    public var folderID: UUID
    public var title: String
    public var chapterCount: Int
    public var report: ImportReport
    /// The book is saved but its files are still in `Books/Staging/`: the rename failed, the book reads from there
    /// and the next launch retries.
    public var filesInStaging: Bool
}

nonisolated enum BookImportError: Error, LocalizedError, Equatable {
    case invalidChapter(String)
    case unreadableCopy(String)

    var errorDescription: String? {
        switch self {
        case .invalidChapter(let title): "The chapter \"\(title)\" could not be converted to text."
        case .unreadableCopy(let message): "The file could not be copied for import: \(message)"
        }
    }
}

/// Seams for tests: each step that can fail on its own.
public struct BookImportHooks {
    /// Runs after the models are inserted and before the save.
    var beforeSave: @MainActor () throws -> Void = {}
    public var save: @MainActor (ModelContext) throws -> Void = { try $0.save() }
    public var move: (URL, URL) throws -> Void = BookStorage.move

    public init() {}
}

/// One chapter, ready to become an entry.
nonisolated struct PreparedChapter: Sendable {
    var id: UUID
    var title: String
    var isPrimary: Bool
    var document: Data
    var documentHash: String
    var sourceRefs: Data?
    var textLength: Int
    var identity: TextIdentity
}

/// Everything the save needs, made away from the main actor.
nonisolated struct PreparedBook: Sendable {
    var folderID: UUID
    var title: String
    var language: String?
    var credits: [Credit]
    var chapters: [PreparedChapter]
    var contents: [BookContentsItem]
    var resources: [BookResourceRef]
    /// The cover's file in staging.
    var coverFile: URL?
    var sourceHash: String
    var sourceFileName: String
    var importerVersion: Int
    var report: ImportReport
}

/// A source reference kept with its chapter's entry.
nonisolated struct BookSourceRef: Codable, Equatable {
    var path: String
    var fragment: String?
    var anchor: String?
    var note: String?
}

/// Imports an EPUB as a folder with its manifest and entries. Order, as in "Import on disk":
/// 1. the source file and the resources are written to `Books/Staging/<folder ID>/`, each resource checked
///    against its hash;
/// 2. the folder, its manifest and its entries are saved in one SwiftData save;
/// 3. the staging directory is renamed to `Books/<folder ID>/`.
/// A failure or a cancellation before the save removes the staging directory at once. After the save the book
/// exists: a failed rename keeps the directory, and the next launch finishes it (`BookStorage.resolveStaging`).
public nonisolated enum BookImportService {
    public static let sourceFileName = "source.epub"

    @MainActor
    public static func importBook(
        from url: URL, into context: ModelContext, storage: BookStorage = BookStorage(),
        hooks: BookImportHooks = BookImportHooks(), speech: BookSpeechSettings = .lastSelected(),
        progress: @escaping @Sendable (BookImportProgress) -> Void = { _ in }
    ) async throws -> BookImportOutcome {
        let folderID = UUID()
        let staging = storage.stagingDirectory(of: folderID)

        BooksPerf.memory("before import")
        let whole = BooksPerf.begin("import")
        let preparing = BooksPerf.begin("import.prepare")
        let prepared: PreparedBook
        do {
            prepared = try await prepare(url, folderID: folderID, storage: storage, progress: progress)
            try Task.checkCancellation()
        } catch {
            try? FileManager.default.removeItem(at: staging)
            throw error
        }
        preparing.end("\(prepared.chapters.count) chapters, \(prepared.resources.count) resources")
        let saving = BooksPerf.begin("import.save")

        // Everything from here to the save runs without a suspension point, so nothing else saves in between.
        progress(BookImportProgress(message: "Saving", fraction: 0.95))
        // The book is inserted and saved in a context of its own: a failure drops that context and never rolls back
        // the caller's, which may hold the user's unsaved changes.
        let work = ModelContext(context.container)
        work.autosaveEnabled = false
        var coverName: String?
        do {
            coverName = installCover(of: prepared)
            _ = try insertModels(for: prepared, coverName: coverName, speech: speech, in: work)
            try hooks.beforeSave()
            try hooks.save(work)
        } catch {
            CoverImageManager.shared.deleteImage(named: coverName)
            try? FileManager.default.removeItem(at: staging)
            throw error
        }

        // The book exists now. A failure to rename leaves it readable from staging.
        saving.end()
        var inStaging = false
        do {
            try hooks.move(staging, storage.directory(of: folderID))
        } catch {
            inStaging = true
        }
        whole.end("\(prepared.chapters.count) chapters")
        BooksPerf.memory("after import")
        progress(BookImportProgress(message: "Done", fraction: 1))
        return BookImportOutcome(
            folderID: folderID, title: prepared.title, chapterCount: prepared.chapters.count,
            report: prepared.report, filesInStaging: inStaging)
    }

    // MARK: - Away from the main actor

    @concurrent
    static func prepare(
        _ url: URL, folderID: UUID, storage: BookStorage, progress: @escaping @Sendable (BookImportProgress) -> Void
    ) async throws -> PreparedBook {
        let fm = FileManager.default
        let staging = storage.stagingDirectory(of: folderID)
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }

        progress(BookImportProgress(message: "Copying the file", fraction: 0))
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        let source = staging.appending(path: sourceFileName)
        do {
            try fm.copyItem(at: url, to: source)
        } catch {
            throw BookImportError.unreadableCopy(error.localizedDescription)
        }
        try Task.checkCancellation()

        // The book is read from the copy it keeps, so the source descriptor describes exactly what was imported.
        let result = try EPUBImporter.importBook(at: source, fileName: url.lastPathComponent) { share in
            progress(BookImportProgress(message: "Reading the book", fraction: 0.05 + share * 0.45))
        }
        let book = result.book

        let entryIDs = Dictionary(uniqueKeysWithValues: book.chapters.map { ($0.id, UUID()) })
        let chapterMap = entryIDs.mapValues(\.uuidString)

        // Resources one at a time, each checked against its hash.
        var resourceFiles: [ResourceID: URL] = [:]
        for (index, resource) in book.resources.enumerated() {
            try Task.checkCancellation()
            resourceFiles[resource.id] = try result.archive.write(resource, to: staging)
            progress(
                BookImportProgress(
                    message: "Saving images", fraction: 0.5 + 0.4 * Double(index + 1) / Double(book.resources.count)))
        }

        var references: [ChapterID: [BookSourceRef]] = [:]
        for reference in book.sourceReferences {
            references[reference.chapter, default: []].append(
                BookSourceRef(
                    path: reference.path, fragment: reference.fragment, anchor: reference.anchor, note: reference.note))
        }

        var chapters: [PreparedChapter] = []
        for (index, chapter) in book.chapters.enumerated() {
            try Task.checkCancellation()
            let title = chapter.title ?? "Chapter \(index + 1)"
            let document = chapter.document.replacingChapterIDs(chapterMap)
            let data = try DocumentCodec.encode(document)
            guard let projection = try? document.projection() else { throw BookImportError.invalidChapter(title) }
            chapters.append(
                PreparedChapter(
                    id: entryIDs[chapter.id] ?? UUID(), title: title, isPrimary: chapter.isPrimary, document: data,
                    documentHash: FileHashing.sha256(data: data),
                    sourceRefs: try references[chapter.id].map { try JSONEncoder().encode($0) },
                    textLength: projection.text.utf16.count, identity: projection.identity))
        }

        return PreparedBook(
            folderID: folderID, title: book.metadata.title, language: book.metadata.language,
            credits: book.metadata.credits.map { Credit(name: $0.name, role: $0.role) }, chapters: chapters,
            contents: convert(book.contents, entryIDs: entryIDs),
            resources: book.resources.map { BookResourceRef(id: $0.id, mediaType: $0.mediaType, hash: $0.hash) },
            coverFile: book.cover.flatMap { resourceFiles[$0] }, sourceHash: book.source.fileHash,
            sourceFileName: sourceFileName, importerVersion: book.source.importerVersion, report: result.report)
    }

    /// Contents with entry IDs in place of the importer's chapter IDs. A target whose chapter is unknown keeps its
    /// label and loses the target (the importer reports none of these in a finished book).
    public static func convert(_ items: [ContentsItem], entryIDs: [ChapterID: UUID]) -> [BookContentsItem] {
        items.map { item in
            BookContentsItem(
                label: item.label, entryID: item.target.flatMap { entryIDs[$0.chapter] },
                anchor: item.target?.anchor, children: convert(item.children, entryIDs: entryIDs))
        }
    }

    // MARK: - On the main actor

    /// The cover as the folder's cover image, so the library shows it. Nil without a readable cover.
    @MainActor
    private static func installCover(of book: PreparedBook) -> String? {
        guard let file = book.coverFile, let image = PlatformImage(contentsOfFile: file.path) else { return nil }
        return CoverImageManager.shared.saveImage(image)
    }

    @MainActor
    @discardableResult
    static func insertModels(
        for book: PreparedBook, coverName: String?, speech: BookSpeechSettings, in context: ModelContext
    ) throws -> Folder {
        let folders = try context.fetch(FetchDescriptor<Folder>())
        let folder = Folder(
            id: book.folderID, name: book.title, sortOrder: (folders.map(\.sortOrder).max() ?? -1) + 1,
            coverImageName: coverName, iconName: "book.fill")
        folder.kind = .book
        folder.credits = book.credits
        folder.language = book.language
        folder.setSpeechSettings(voice: speech.voice, speed: speech.speed, now: speech.updatedAt)
        if let coverName, let url = CoverImageManager.shared.getURL(for: coverName) {
            folder.coverHash = try FileHashing.sha256(url: url)
        }
        context.insert(folder)

        let manifest = BookManifest(
            contents: try JSONEncoder().encode(book.contents), resources: try JSONEncoder().encode(book.resources),
            sourceFormat: "epub", sourceHash: book.sourceHash, sourceFileName: book.sourceFileName,
            importerVersion: book.importerVersion)
        context.insert(manifest)
        folder.bookManifest = manifest
        folder.bookDataHash = try BookDataPayload(
            contents: book.contents, resources: book.resources, sourceFormat: "epub", sourceHash: book.sourceHash,
            importerVersion: book.importerVersion,
            sourceRefs: Dictionary(
                uniqueKeysWithValues: book.chapters.compactMap { chapter in
                    chapter.sourceRefs.map { (chapter.id.uuidString, $0) }
                })
        ).hash

        let now = Date.now
        for (index, chapter) in book.chapters.enumerated() {
            let entry = Entry(
                id: chapter.id, title: chapter.title, body: "", createdAt: now, updatedAt: now, sortOrder: index,
                folder: folder)
            entry.contentKind = .document
            entry.isPrimary = chapter.isPrimary
            entry.documentHash = chapter.documentHash
            entry.sourceRefs = chapter.sourceRefs
            entry.renderedTextLength = chapter.textLength
            entry.projectionVersion = chapter.identity.version
            entry.renderedTextHash = chapter.identity.hash
            context.insert(entry)
            let content = EntryContent(document: chapter.document)
            context.insert(content)
            entry.content = content
        }
        return folder
    }
}
