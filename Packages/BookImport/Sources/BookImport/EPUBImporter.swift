import Foundation

/// Imports an EPUB file into a `BookDocument`. Rules: `docs/books-data-model.md#epub-import`.
public enum EPUBImporter {
    /// Raised when the conversion changes. Informational: it never makes a book unreadable.
    public static let importerVersion = 1

    /// Converts the book. Honors cancellation of the calling task between chapters (`CancellationError`) and
    /// reports the share of the chapters converted, 0 to 1.
    /// - Parameter fileName: the name the user knows the file by, when `url` is a copy named otherwise. Without its
    ///   extension it is the title of a book that has none.
    public static func importBook(
        at url: URL, fileName: String? = nil, limits: ImportLimits = .default,
        progress: (@Sendable (Double) -> Void)? = nil
    ) throws -> ImportResult {
        var report = ImportReport()
        let archive = try EPUBArchive(url: url, limits: limits)
        let encryption = EPUBPackageReader.readEncryption(archive, report: &report)
        let package = try EPUBPackageReader.read(archive, report: &report)

        // Obfuscated fonts change only the fonts. Other encrypted files are unreadable unless they parse.
        let obfuscated = encryption.filter { EPUBPackageReader.obfuscation.contains($0.value) }.keys
        if !obfuscated.isEmpty {
            report.add(.note, .encryption, path: nil, "obfuscated fonts ignored", count: obfuscated.count)
        }
        let encrypted = Set(encryption.filter { !EPUBPackageReader.obfuscation.contains($0.value) }.keys)

        // The reading order. A document named twice is read once.
        var chapterIDs: [String: ChapterID] = [:]
        var spine: [(item: SpineItem, id: ChapterID)] = []
        for item in package.spine {
            if chapterIDs[item.item.path] != nil {
                report.add(
                    .warning, .spine, path: package.opfPath, "\(item.item.path) is in the spine twice; kept once")
                continue
            }
            let id = "c\(spine.count + 1)"
            chapterIDs[item.item.path] = id
            spine.append((item, id))
        }

        let mediaTypes = Dictionary(package.manifest.values.map { ($0.path, $0.mediaType) }) { first, _ in first }
        let spinePaths = Set(spine.map(\.item.item.path))
        let resources = ResourceStore(
            archive: archive, mediaTypes: mediaTypes, unreadable: encrypted.subtracting(spinePaths))
        let lookup = BookLookup(chapterIDs: chapterIDs)

        var converted: [ConvertedChapter] = []
        var drm: [String] = []
        for (position, (spineItem, id)) in spine.enumerated() {
            try Task.checkCancellation()
            progress?(Double(position) / Double(max(spine.count, 1)))
            let path = spineItem.item.path
            let mediaType = spineItem.item.mediaType.lowercased()
            if mediaType.hasPrefix("image/") && mediaType != "image/svg+xml" {
                let resource = try resources.register(path, report: &report, from: nil)
                let document = ChapterDocument(blocks: [Block(content: .image(Image(resource: resource)))])
                converted.append(
                    ConvertedChapter(id: id, path: path, isPrimary: spineItem.linear, document: document, fragments: [])
                )
                continue
            }
            let isMarkup =
                ["application/xhtml+xml", "text/html", "image/svg+xml", "application/xml", "text/xml"].contains(
                    mediaType)
                || ["xhtml", "html", "htm", "xml", "svg"].contains((path as NSString).pathExtension.lowercased())
            guard isMarkup else {
                report.add(
                    .loss, .spine, path: path, "the reading order holds a \(mediaType) file; it has no text here")
                converted.append(
                    ConvertedChapter(
                        id: id, path: path, isPrimary: spineItem.linear, document: ChapterDocument(blocks: []),
                        fragments: []))
                continue
            }
            let data = try archive.read(path)
            let root: XMLTag
            do {
                root = try XMLTree.parse(data, path: path, maxDepth: limits.maxXMLDepth, xhtmlEntities: true)
            } catch let error as ImportError {
                // An encrypted document that does not parse is the one case of DRM: its text cannot be read.
                if case .unparsableXML = error, encrypted.contains(path) {
                    drm.append(path)
                    continue
                }
                throw error
            }
            if encrypted.contains(path) {
                report.add(.note, .encryption, path: path, "listed as encrypted, but the text is readable")
            }
            let converter = XHTMLConverter(
                path: path, chapterID: id, lookup: lookup, resources: resources, report: report)
            converted.append(try converter.convert(root: root, isPrimary: spineItem.linear))
            report = converter.finishedReport
        }
        if !drm.isEmpty { throw ImportError.drmProtected(drm) }

        let rawContents = EPUBPackageReader.readContents(archive, package: package, report: &report)
        converted = converted.flatMap { $0.split(by: rawContents) }

        // Every chapter has its IDs now.
        let resolver = LinkResolver(converted)
        var chapters: [Chapter] = []
        for chapter in converted {
            let document = resolver.resolve(chapter, report: &report)
            chapters.append(Chapter(id: chapter.id, title: nil, isPrimary: chapter.isPrimary, document: document))
        }

        let contents = resolveContents(rawContents, chapterIDs: chapterIDs, resolver: resolver, report: &report)
        for index in chapters.indices {
            chapters[index].title =
                contentsTitle(for: chapters[index].id, in: contents) ?? firstHeading(chapters[index].document)
                ?? firstBoldParagraph(chapters[index].document)
        }

        var cover: ResourceID?
        if let item = package.coverItem {
            let id = try resources.register(item.path, report: &report, from: nil)
            if resources.resources.contains(where: { $0.id == id }) { cover = id }
        }

        let fileTitle = ((fileName ?? url.lastPathComponent) as NSString).deletingPathExtension
        let metadata = BookMetadata(
            title: package.title ?? fileTitle, credits: package.credits, language: package.language)
        if package.title == nil {
            report.add(.warning, .metadata, path: package.opfPath, "no title; the file name is used")
        }

        var references: [SourceReference] = []
        for chapter in converted {
            // The path alone means the start of the document, which is in its first part.
            if chapter.splitFrom == nil {
                references.append(SourceReference(path: chapter.path, chapter: chapter.id))
            }
            for (fragment, location) in chapter.fragments {
                switch location {
                case .start:
                    references.append(SourceReference(path: chapter.path, fragment: fragment, chapter: chapter.id))
                case .anchor(let id):
                    references.append(
                        SourceReference(path: chapter.path, fragment: fragment, chapter: chapter.id, anchor: id))
                case .note(let id):
                    references.append(
                        SourceReference(path: chapter.path, fragment: fragment, chapter: chapter.id, note: id))
                }
            }
        }

        report.chapters = chapters.enumerated().map { index, chapter in
            statistics(chapter, path: converted[index].path, report: &report)
        }

        let book = BookDocument(
            metadata: metadata, cover: cover, contents: contents, chapters: chapters, resources: resources.resources,
            sourceReferences: references,
            source: SourceDescriptor(
                format: "epub", fileHash: try sha256Hex(ofFileAt: url), importerVersion: importerVersion))
        return ImportResult(book: book, report: report, archive: BookArchive(archive))
    }

    // MARK: Contents

    private static func resolveContents(
        _ raw: [RawContentsItem], chapterIDs: [String: ChapterID], resolver: LinkResolver, report: inout ImportReport
    ) -> [ContentsItem] {
        raw.map { item in
            var result = ContentsItem(label: item.label)
            if let path = item.path {
                if let chapter = chapterIDs[path] {
                    switch resolver.resolve(chapter, fragment: item.fragment) {
                    case .anchor(let holder, let id): result.target = ContentsTarget(chapter: holder, anchor: id)
                    case .start: result.target = ContentsTarget(chapter: chapter)
                    case .note, .missing:
                        result.target = ContentsTarget(chapter: chapter)
                        report.add(.warning, .missingAnchor, path: path, "contents: \(item.fragment ?? "")")
                    }
                } else {
                    report.add(.loss, .contents, path: path, "\"\(item.label)\" points outside the reading order")
                }
            }
            result.children = resolveContents(
                item.children, chapterIDs: chapterIDs, resolver: resolver, report: &report)
            return result
        }
    }

    /// The label of the first item that targets the chapter, preferring one that targets its start.
    private static func contentsTitle(for chapter: ChapterID, in items: [ContentsItem]) -> String? {
        var first: String?
        func walk(_ items: [ContentsItem]) -> String? {
            for item in items {
                if let target = item.target, target.chapter == chapter, !item.label.isEmpty {
                    if target.anchor == nil { return item.label }
                    if first == nil { first = item.label }
                }
                if let found = walk(item.children) { return found }
            }
            return nil
        }
        return walk(items) ?? first
    }

    /// The longest a title set as a bold paragraph can be.
    static let boldTitleLimit = 60

    /// The text of the chapter's first block when it is a short paragraph set entirely in bold and not ending in a
    /// full stop: a heading that the book did not mark as one. Nothing else qualifies, so a chapter without a
    /// title stays without one rather than taking a line of its text.
    private static func firstBoldParagraph(_ document: ChapterDocument) -> String? {
        guard let first = document.blocks.first, case .paragraph(let inlines) = first.content else { return nil }
        var text = ""
        for inline in inlines {
            switch inline {
            case .text(let run):
                if !run.text.allSatisfy(\.isWhitespace), !run.marks.contains(.strong) { return nil }
                text += run.text
            case .anchor: break
            default: return nil
            }
        }
        let title = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        // A closing quote or bracket, with spaces around it (« Non ! »), does not hide the end of a sentence: "No." and Why? are speech, not titles.
        let closers = CharacterSet(charactersIn: "\"'”’»)]}")
        let ending = title.unicodeScalars.reversed().first {
            !closers.contains($0) && !$0.properties.isWhitespace
        }
        guard !title.isEmpty, title.count <= boldTitleLimit, let ending, !".?!…".unicodeScalars.contains(ending)
        else { return nil }
        return title
    }

    private static func firstHeading(_ document: ChapterDocument) -> String? {
        func find(_ blocks: [Block]) -> String? {
            for block in blocks {
                switch block.content {
                case .heading(_, let inlines):
                    var text = ""
                    for inline in inlines {
                        switch inline {
                        case .text(let run): text += run.text
                        case .link(let link): text += link.runs.map(\.text).joined()
                        case .noteRef: break
                        default: break
                        }
                    }
                    if !text.isEmpty { return text }
                case .quotation(let inner): if let found = find(inner) { return found }
                case .list(let list): for item in list.items { if let found = find(item.blocks) { return found } }
                default: break
                }
            }
            return nil
        }
        return find(document.blocks)
    }

    private static func statistics(_ chapter: Chapter, path: String, report: inout ImportReport) -> ChapterReport {
        let main = try? chapter.document.projection()
        var notesLength = 0
        for id in chapter.document.notes.keys.sorted() {
            if let note = try? chapter.document.projection(of: .note(id)) {
                notesLength += note.text.utf16.count
            }
        }
        return ChapterReport(
            id: chapter.id, path: path, title: chapter.title, textLength: main?.text.utf16.count ?? 0,
            notesLength: notesLength, blockCount: main?.blocks.count ?? 0, noteCount: chapter.document.notes.count)
    }
}
