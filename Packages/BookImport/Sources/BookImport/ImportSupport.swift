import Foundation

/// Bounds on what an imported file may unpack to. The file is untrusted.
public struct ImportLimits: Equatable, Sendable {
    /// The sum of the declared sizes of all entries, and of the bytes actually read.
    public var maxTotalBytes: Int
    /// One entry, declared and actually read.
    public var maxEntryBytes: Int
    public var maxEntryCount: Int
    /// Nesting of one XML document. The converter recurses over it.
    public var maxXMLDepth: Int

    public init(
        maxTotalBytes: Int = 512 << 20,
        maxEntryBytes: Int = 128 << 20,
        maxEntryCount: Int = 20_000,
        maxXMLDepth: Int = 256
    ) {
        self.maxTotalBytes = maxTotalBytes
        self.maxEntryBytes = maxEntryBytes
        self.maxEntryCount = maxEntryCount
        self.maxXMLDepth = maxXMLDepth
    }

    public static let `default` = ImportLimits()
}

/// Why an import failed. A file that cannot be read is an error naming the file; the importer never guesses.
public enum ImportError: Error, Equatable, Sendable {
    /// The file is not a ZIP archive, or its directory cannot be read.
    case unreadableArchive(String)
    /// A path of the archive or of a reference in the package leaves the archive.
    case unsafePath(String)
    case archiveTooLarge(String)
    case missingFile(String)
    case unparsableXML(path: String, line: Int, column: Int, message: String)
    /// `container.xml` or the package document lacks something the import needs.
    case invalidPackage(path: String, message: String)
    /// The text of these documents is encrypted. Encrypted fonts alone never cause this.
    case drmProtected([String])
    /// A file of the archive does not have the bytes the import hashed.
    case resourceHashMismatch(String)
}

extension ImportError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .unreadableArchive(let message): "The file is not a readable EPUB archive: \(message)"
        case .unsafePath(let path): "The EPUB refers to a path outside the archive: \(path)"
        case .archiveTooLarge(let message): "The EPUB unpacks to more than the import allows: \(message)"
        case .missingFile(let path): "The EPUB has no file \(path)."
        case .unparsableXML(let path, let line, let column, let message):
            "\(path) is not well-formed XML (line \(line), column \(column)): \(message)"
        case .invalidPackage(let path, let message): "\(path): \(message)"
        case .drmProtected(let paths):
            "The EPUB is protected by DRM: the text of \(paths.joined(separator: ", ")) is encrypted."
        case .resourceHashMismatch(let path): "\(path) changed while the book was being saved."
        }
    }
}

/// What an import changed, dropped or repaired. Nothing in it stops the import.
public struct ImportIssue: Equatable, Sendable {
    public enum Severity: String, Sendable {
        /// Information the book had is not in the result, or is reduced to readable text.
        case loss
        /// The source is inconsistent and the importer repaired it.
        case warning
        /// Worth knowing, nothing lost.
        case note
    }

    public enum Kind: String, Sendable {
        case unsupportedElement
        case droppedFormatting
        case hiddenText
        case missingResource
        case externalResource
        case unsafeReference
        case brokenLink
        case missingAnchor
        case duplicateAnchor
        case danglingAnchor
        case detachedNoteLink
        case emptyNoteLabel
        case numbering
        case contents
        case spine
        case metadata
        case encryption
        case softHyphen
    }

    public var severity: Severity
    public var kind: Kind
    /// The source file, when the issue belongs to one.
    public var path: String?
    /// What it is about: an element name, a fragment, a message.
    public var detail: String
    public var count: Int

    public init(severity: Severity, kind: Kind, path: String?, detail: String, count: Int = 1) {
        self.severity = severity
        self.kind = kind
        self.path = path
        self.detail = detail
        self.count = count
    }
}

public struct ChapterReport: Equatable, Sendable {
    public var id: ChapterID
    public var path: String
    public var title: String?
    /// UTF-16 length of the main flow's projected text.
    public var textLength: Int
    /// UTF-16 length of the detached notes' texts together.
    public var notesLength: Int
    public var blockCount: Int
    public var noteCount: Int
}

public struct ImportReport: Equatable, Sendable {
    public var chapters: [ChapterReport] = []
    /// Equal issues of one file are merged, with a count.
    public var issues: [ImportIssue] = []

    public var losses: [ImportIssue] { issues.filter { $0.severity == .loss } }
    public var warnings: [ImportIssue] { issues.filter { $0.severity == .warning } }

    mutating func add(
        _ severity: ImportIssue.Severity, _ kind: ImportIssue.Kind, path: String?, _ detail: String, count: Int = 1
    ) {
        if let index = issues.firstIndex(where: {
            $0.severity == severity && $0.kind == kind && $0.path == path && $0.detail == detail
        }) {
            issues[index].count += count
        } else {
            issues.append(ImportIssue(severity: severity, kind: kind, path: path, detail: detail, count: count))
        }
    }
}

public struct ImportResult: Sendable {
    public var book: BookDocument
    public var report: ImportReport
    /// The source archive, open: the book's resources are still in it.
    public var archive: BookArchive
}
