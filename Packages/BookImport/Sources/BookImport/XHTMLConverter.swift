import Foundation

/// Where a source fragment ended up.
enum FragmentLocation: Equatable {
    /// The start of the chapter: `html` or `body` ids, and ids with nothing after them.
    case start
    case anchor(AnchorID)
    case note(String)
}

/// One spine document, or a part of one (`split(by:)`), turned into a chapter document. Links to other
/// places of the book are still provisional: they hold the source fragment in place of an anchor ID, and
/// `LinkResolver` replaces them once every chapter has its IDs.
struct ConvertedChapter {
    var id: ChapterID
    var path: String
    var isPrimary: Bool
    var document: ChapterDocument
    /// Source fragments in document order, with where each went.
    var fragments: [(fragment: String, location: FragmentLocation)]
    /// For a later part of a split document, the ID provisional links name the document by: that of its first part.
    var splitFrom: ChapterID?
}

/// What the converter needs to know about the rest of the book.
struct BookLookup {
    /// Spine paths to chapter IDs.
    var chapterIDs: [String: ChapterID]
}

/// Converts one parsed XHTML document. It follows the rules of `docs/books-data-model.md#epub-import`.
final class XHTMLConverter {
    private let path: String
    private let chapterID: ChapterID
    private let lookup: BookLookup
    private let resources: ResourceStore
    private var report: ImportReport

    private var anchorCounter = 0
    private var fragments: [String: FragmentLocation] = [:]
    private var fragmentOrder: [String] = []
    private var notes: [String: [Block]] = [:]
    /// Detached note elements by identity, and the fragments that name them.
    private var detached: [ObjectIdentifier: String] = [:]
    private var documentLanguage: String?

    init(path: String, chapterID: ChapterID, lookup: BookLookup, resources: ResourceStore, report: ImportReport) {
        self.path = path
        self.chapterID = chapterID
        self.lookup = lookup
        self.resources = resources
        self.report = report
    }

    /// The report with what this conversion added.
    var finishedReport: ImportReport { report }

    func convert(root: XMLTag, isPrimary: Bool) throws -> ConvertedChapter {
        documentLanguage = Self.language(of: root)
        prescan(root)

        var context = Context(language: documentLanguage, treeLanguage: documentLanguage)
        context.blockLanguage = documentLanguage
        let scope = Scope()
        // `html` and `body` ids point at the start of the chapter.
        for element in [root, root.firstChild("body")].compactMap({ $0 }) {
            if let id = element.attribute("id"), !id.isEmpty { register(id, .start) }
        }
        let body = root.name == "html" ? (root.firstChild("body") ?? root) : root
        if root.name == "svg" {
            try visit(root, context, scope)
        } else {
            try visitChildren(of: body, context, scope)
        }
        flush(scope, context)
        finish(scope)

        let document = ChapterDocument(language: documentLanguage, blocks: scope.blocks, notes: notes)
        return ConvertedChapter(
            id: chapterID, path: path, isPrimary: isPrimary, document: document,
            fragments: fragmentOrder.map { ($0, fragments[$0] ?? .start) })
    }

    // MARK: Context

    struct Context {
        /// The language in effect in the source.
        var language: String?
        /// The language of the nearest text block or container the text belongs to.
        var blockLanguage: String?
        /// The language the document tree already implies here: what a node inherits without saying it.
        var treeLanguage: String?
        var marks: Set<Mark> = []
        var link: LinkInfo?
        var preformatted = false
        var kind: TextKind = .paragraph
    }

    enum TextKind: Equatable {
        case paragraph
        case heading(Int)
    }

    struct LinkInfo {
        var serial: Int
        var target: LinkTarget
    }

    private var linkSerial = 0

    /// A scope's blocks, the fragments waiting for the next block and the text block being collected.
    final class Scope {
        var blocks: [Block] = []
        var pending: [String] = []
        var builder: TextBuilder?
    }

    enum Piece {
        case text(String, marks: Set<Mark>, language: String?, link: LinkInfo?, preformatted: Bool)
        case anchor(String)
        case noteRef(label: String, target: NoteTarget)
        case hardBreak
    }

    final class TextBuilder {
        var kind: TextKind
        var language: String?
        var treeLanguage: String?
        var pieces: [Piece] = []

        init(kind: TextKind, language: String?, treeLanguage: String?) {
            self.kind = kind
            self.language = language
            self.treeLanguage = treeLanguage
        }
    }

    static func language(of element: XMLTag) -> String? {
        let value = element.attribute("lang", in: XMLNamespace.xml) ?? element.attribute("lang")
        guard let value = value?.trimmingCharacters(in: .whitespaces), !value.isEmpty else { return nil }
        return value
    }

    // MARK: Prescan

    private static func tokens(_ element: XMLTag, _ name: String, in namespace: String = "") -> Set<String> {
        let value = namespace.isEmpty ? element.attribute(name) : element.attribute(name, in: namespace)
        return Set((value ?? "").split(whereSeparator: \.isWhitespace).map(String.init))
    }

    private static let noteTypes: Set<String> = ["footnote", "endnote", "rearnote"]
    private static let noteRoles: Set<String> = ["doc-footnote", "doc-endnote"]

    /// A note is marked explicitly. `aside` alone is not a mark.
    private static func isMarkedNote(_ element: XMLTag) -> Bool {
        !tokens(element, "type", in: XMLNamespace.epub).isDisjoint(with: noteTypes)
            || !tokens(element, "role").isDisjoint(with: noteRoles)
    }

    /// Finds which marked notes the chapter references, so they can be detached while converting.
    private func prescan(_ root: XMLTag) {
        var candidates: [(element: XMLTag, id: String)] = []
        var references: [(fragment: String, outermostNote: ObjectIdentifier?)] = []

        func walk(_ element: XMLTag, inside note: ObjectIdentifier?) {
            if Self.skipped.contains(element.name) || Self.isHidden(element) { return }
            var note = note
            if note == nil, Self.isMarkedNote(element), let id = element.attribute("id"), !id.isEmpty {
                candidates.append((element, id))
                note = ObjectIdentifier(element)
            }
            if element.name == "a", let href = element.attribute("href") {
                let reference = ArchivePath.resolve(href, from: path)
                if reference.path == path, let fragment = reference.fragment, !fragment.isEmpty,
                    !Self.visibleText(element).isEmpty
                {
                    references.append((fragment, note))
                }
            }
            for child in element.childElements { walk(child, inside: note) }
        }
        walk(root, inside: nil)

        var counter = 0
        for (element, id) in candidates {
            // A reference inside the note itself does not count. Of two notes with one id, only the first is detached.
            guard noteIDs[id] == nil else { continue }
            if references.contains(where: { $0.fragment == id && $0.outermostNote != ObjectIdentifier(element) }) {
                counter += 1
                noteIDs[id] = "n\(counter)"
                detached[ObjectIdentifier(element)] = "n\(counter)"
            }
        }
    }

    /// Detached note IDs by the fragment of the note's element.
    private var noteIDs: [String: String] = [:]

    // MARK: Element classes

    /// Elements that carry no readable content of the page.
    private static let skipped: Set<String> = ["head", "script", "style", "template", "title", "meta", "link", "base"]

    private static let containers: Set<String> = [
        "html", "body", "div", "section", "article", "aside", "nav", "header", "footer", "main", "figure",
        "figcaption", "details", "summary", "address", "form", "fieldset", "legend", "center", "hgroup", "dd", "dt",
        "dl", "li", "td", "th", "caption", "tr", "thead", "tbody", "tfoot", "colgroup", "table", "optgroup",
    ]

    private static let emphasis: Set<String> = ["em", "i", "cite", "dfn", "var"]
    private static let strong: Set<String> = ["b", "strong"]

    /// Inline elements whose formatting the document model does not keep. The text stays.
    private static let droppedFormatting: Set<String> = [
        "sup", "sub", "code", "kbd", "samp", "tt", "q", "mark", "s", "strike", "del", "u",
    ]

    /// Inline elements with nothing to keep.
    private static let transparent: Set<String> = [
        "span", "abbr", "acronym", "small", "big", "font", "time", "bdi", "bdo", "wbr", "ruby", "rt", "rp", "data",
        "label", "output", "ins", "nobr", "a", "picture", "source", "track", "param", "noscript", "tbody",
    ]

    /// Elements whose content is kept as readable descendants and counted as a loss.
    private static let unsupported: Set<String> = [
        "object", "embed", "audio", "video", "iframe", "canvas", "math", "table", "dl", "input", "button", "select",
        "textarea", "map", "area", "applet", "frameset", "frame",
    ]

    static func isHidden(_ element: XMLTag) -> Bool {
        if element.attribute("hidden") != nil { return true }
        guard let style = element.attribute("style") else { return false }
        let compact = style.lowercased().filter { !$0.isWhitespace }
        return compact.contains("display:none") || compact.contains("visibility:hidden")
    }

    /// The text a reader sees below an element, whitespace collapsed.
    static func visibleText(_ element: XMLTag) -> String {
        // The element itself may be hidden: its text is what a hidden element would have shown.
        func collect(_ element: XMLTag, into result: inout String) {
            for child in element.children {
                switch child {
                case .text(let text): result += text
                case .element(let inner):
                    if !skipped.contains(inner.name) && !isHidden(inner) { collect(inner, into: &result) }
                }
            }
        }
        var raw = ""
        collect(element, into: &raw)
        return collapseWhitespace(removingSoftHyphens(raw))
    }

    // MARK: Fragments and anchors

    private func register(_ fragment: String, _ location: FragmentLocation) {
        if fragments[fragment] != nil {
            report.add(.warning, .duplicateAnchor, path: path, fragment)
            return
        }
        fragments[fragment] = location
        fragmentOrder.append(fragment)
    }

    /// Issues one anchor for a position that several source fragments name.
    private func issueAnchor(_ names: [String]) -> AnchorID? {
        let fresh = names.filter { fragments[$0] == nil }
        let repeated = Set(names).subtracting(fresh)
        for name in repeated { report.add(.warning, .duplicateAnchor, path: path, name) }
        guard !fresh.isEmpty else { return nil }
        anchorCounter += 1
        let id = "a\(anchorCounter)"
        for name in fresh { register(name, .anchor(id)) }
        return id
    }

    private func ids(of element: XMLTag) -> [String] {
        guard let id = element.attribute("id"), !id.isEmpty else { return [] }
        return [id]
    }

    /// Ids below an element that is dropped from the text still lead somewhere: to the next block.
    private func collectIDs(below element: XMLTag, into scope: Scope) {
        scope.pending += ids(of: element)
        for child in element.childElements { collectIDs(below: child, into: scope) }
    }

    /// Fragments left over at the end of a scope point at its last block, or at the start.
    private func finish(_ scope: Scope) {
        guard !scope.pending.isEmpty else { return }
        let names = scope.pending
        scope.pending = []
        if let last = scope.blocks.indices.last {
            if scope.blocks[last].anchor == nil {
                scope.blocks[last].anchor = issueAnchor(names)
            } else if let existing = scope.blocks[last].anchor {
                for name in names where fragments[name] == nil { register(name, .anchor(existing)) }
            }
        } else {
            for name in names where fragments[name] == nil { register(name, .start) }
        }
    }

    private func emit(_ content: Block.Content, language: String?, _ scope: Scope) {
        let names = scope.pending
        scope.pending = []
        scope.blocks.append(Block(anchor: issueAnchor(names), language: language, content: content))
    }

    // MARK: Traversal

    private func visitChildren(of element: XMLTag, _ context: Context, _ scope: Scope) throws {
        for child in element.children {
            switch child {
            case .text(let text):
                addText(text, context, scope)
            case .element(let inner):
                try visit(inner, context, scope)
            }
        }
    }

    private func addText(_ source: String, _ context: Context, _ scope: Scope) {
        let text = removingSoftHyphens(source)
        if text.utf8.count != source.utf8.count {
            let removed = source.unicodeScalars.count - text.unicodeScalars.count
            report.add(.note, .softHyphen, path: path, "soft hyphens removed", count: removed)
        }
        if scope.builder == nil {
            // Whitespace between blocks starts nothing.
            if text.unicodeScalars.allSatisfy(isASCIIWhitespace) && !context.preformatted { return }
            open(scope, context)
        }
        if context.preformatted {
            let lines = text.replacingOccurrences(of: "\r\n", with: "\n").split(
                separator: "\n", omittingEmptySubsequences: false)
            for (index, line) in lines.enumerated() {
                if index > 0 { scope.builder?.pieces.append(.hardBreak) }
                if !line.isEmpty {
                    scope.builder?.pieces.append(
                        .text(
                            String(line), marks: context.marks, language: context.language, link: context.link,
                            preformatted: true))
                }
            }
        } else {
            scope.builder?.pieces.append(
                .text(text, marks: context.marks, language: context.language, link: context.link, preformatted: false))
        }
    }

    private func open(_ scope: Scope, _ context: Context) {
        scope.builder = TextBuilder(
            kind: context.kind, language: context.blockLanguage ?? context.language, treeLanguage: context.treeLanguage)
    }

    private func visit(_ element: XMLTag, _ inherited: Context, _ scope: Scope, isNoteRoot: Bool = false) throws {
        let name = element.name
        if Self.skipped.contains(name) { return }
        if Self.isHidden(element) {
            let hidden = Self.visibleText(element)
            if !hidden.isEmpty {
                report.add(.loss, .hiddenText, path: path, "hidden text omitted", count: hidden.utf16.count)
            }
            collectIDs(below: element, into: scope)
            return
        }
        if !isNoteRoot, let noteID = detached[ObjectIdentifier(element)] {
            try convertNote(element, id: noteID, inherited)
            return
        }

        var context = inherited
        if let language = Self.language(of: element) { context.language = language }
        let ownIDs = isNoteRoot ? [] : ids(of: element)

        switch name {
        case "p", "h1", "h2", "h3", "h4", "h5", "h6", "pre":
            flush(scope, inherited)
            scope.pending += ownIDs
            context.kind = name.count == 2 && name.hasPrefix("h") ? .heading(Int(name.dropFirst()) ?? 1) : .paragraph
            context.blockLanguage = context.language
            if name == "pre" {
                context.preformatted = true
                report.add(.loss, .droppedFormatting, path: path, "pre")
            }
            try visitChildren(of: element, context, scope)
            flush(scope, context)
            context.preformatted = false

        case "ul", "ol", "menu", "dir":
            flush(scope, inherited)
            scope.pending += ownIDs
            try emitList(element, context, scope)

        case "blockquote":
            flush(scope, inherited)
            scope.pending += ownIDs
            let inner = Scope()
            var innerContext = context
            innerContext.treeLanguage = context.language
            innerContext.blockLanguage = context.language
            try visitChildren(of: element, innerContext, inner)
            flush(inner, innerContext)
            finish(inner)
            if inner.blocks.isEmpty { break }
            emit(.quotation(blocks: inner.blocks), language: Self.blockLanguage(context), scope)

        case "hr":
            flush(scope, inherited)
            scope.pending += ownIDs
            emit(.sceneBreak, language: nil, scope)

        case "img":
            flush(scope, inherited)
            scope.pending += ownIDs
            try emitImage(source: element.attribute("src"), alt: element.attribute("alt"), scope, context)

        case "svg":
            flush(scope, inherited)
            scope.pending += ownIDs
            let images = element.descendants(named: "image")
            if images.isEmpty {
                report.add(.loss, .unsupportedElement, path: path, "svg")
                try visitChildren(of: element, context, scope)
                flush(scope, context)
            } else {
                for image in images {
                    let source = image.attribute("href", in: XMLNamespace.xlink) ?? image.attribute("href")
                    scope.pending += ids(of: image)
                    try emitImage(source: source, alt: nil, scope, context)
                }
            }

        case "br":
            if let builder = scope.builder { builder.pieces.append(.hardBreak) }

        case "a":
            try visitLink(element, context, scope, ownIDs: ownIDs)

        default:
            if Self.containers.contains(name) {
                flush(scope, inherited)
                scope.pending += ownIDs
                if Self.unsupported.contains(name) { report.add(.loss, .unsupportedElement, path: path, name) }
                context.blockLanguage = context.language
                try visitChildren(of: element, context, scope)
                flush(scope, context)
                return
            }
            // Inline content. An id becomes an anchor at this place.
            if Self.emphasis.contains(name) {
                context.marks.insert(.emphasis)
            } else if Self.strong.contains(name) {
                context.marks.insert(.strong)
            } else if Self.droppedFormatting.contains(name) {
                report.add(.loss, .droppedFormatting, path: path, name)
            } else if Self.unsupported.contains(name) {
                report.add(.loss, .unsupportedElement, path: path, name)
            } else if !Self.transparent.contains(name) {
                report.add(.loss, .unsupportedElement, path: path, name)
            }
            addAnchors(ownIDs, context, scope)
            try visitChildren(of: element, context, scope)
        }
    }

    private static func blockLanguage(_ context: Context) -> String? {
        context.language != context.treeLanguage ? context.language : nil
    }

    private func addAnchors(_ names: [String], _ context: Context, _ scope: Scope) {
        guard !names.isEmpty else { return }
        if scope.builder == nil { open(scope, context) }
        for name in names { scope.builder?.pieces.append(.anchor(name)) }
    }

    // MARK: Lists

    private func emitList(_ element: XMLTag, _ context: Context, _ scope: Scope) throws {
        let ordered = element.name == "ol"
        var style = ListStyle.decimal
        var start: Int?
        if ordered {
            switch element.attribute("type") {
            case "a": style = .lowerAlpha
            case "A": style = .upperAlpha
            case "i": style = .lowerRoman
            case "I": style = .upperRoman
            default: break
            }
            // As in browsers, a number that does not fit 32 bits is no start.
            start = element.attribute("start").flatMap { Int32($0.trimmingCharacters(in: .whitespaces)) }.map(Int.init)
            if element.attribute("reversed") != nil {
                report.add(.loss, .numbering, path: path, "reversed list")
            }
        }
        var itemContext = context
        itemContext.treeLanguage = context.language
        var items: [ListItem] = []
        var removedNotes = false
        for child in element.children {
            switch child {
            case .text(let text):
                if text.unicodeScalars.allSatisfy(isASCIIWhitespace) { continue }
                let inner = Scope()
                addText(text, itemContext, inner)
                flush(inner, itemContext)
                finish(inner)
                items.append(ListItem(blocks: inner.blocks))
            case .element(let inner):
                if Self.skipped.contains(inner.name) { continue }
                if Self.isHidden(inner) {
                    let hidden = Self.visibleText(inner)
                    if !hidden.isEmpty {
                        report.add(.loss, .hiddenText, path: path, "hidden text omitted", count: hidden.utf16.count)
                    }
                    continue
                }
                if let noteID = detached[ObjectIdentifier(inner)] {
                    try convertNote(inner, id: noteID, context)
                    removedNotes = true
                    continue
                }
                var liContext = itemContext
                if let language = Self.language(of: inner) { liContext.language = language }
                liContext.blockLanguage = liContext.language
                let itemScope = Scope()
                if inner.name == "li" {
                    if inner.attribute("value") != nil { report.add(.loss, .numbering, path: path, "li value") }
                    try visitChildren(of: inner, liContext, itemScope)
                } else {
                    try visit(inner, liContext, itemScope)
                }
                flush(itemScope, liContext)
                finish(itemScope)
                var item = ListItem(blocks: itemScope.blocks)
                if inner.name == "li" {
                    item.anchor = issueAnchor(ids(of: inner))
                    if liContext.language != context.language { item.language = liContext.language }
                }
                items.append(item)
            }
        }
        if removedNotes && ordered && !items.isEmpty {
            report.add(.warning, .numbering, path: path, "notes were detached from a list that keeps other items")
        }
        if items.isEmpty { return }
        let list = List(ordered: ordered, start: start, style: style, items: items)
        emit(.list(list), language: Self.blockLanguage(context), scope)
    }

    // MARK: Images

    private func emitImage(source: String?, alt: String?, _ scope: Scope, _ context: Context) throws {
        let altText = alt.map(collapseWhitespace).flatMap { $0.isEmpty ? nil : $0 }
        guard let source, !source.trimmingCharacters(in: .whitespaces).isEmpty else { return }
        if Self.hasScheme(source) {
            report.add(.loss, .externalResource, path: path, source)
            return
        }
        let reference = ArchivePath.resolve(source, from: path)
        guard let target = reference.path, !target.isEmpty else {
            report.add(.warning, .unsafeReference, path: path, source)
            return
        }
        let id = try resources.register(target, report: &report, from: path)
        emit(.image(Image(resource: id, alt: altText)), language: nil, scope)
    }

    static func hasScheme(_ href: String) -> Bool {
        let trimmed = href.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let colon = trimmed.firstIndex(of: ":") else { return false }
        let scheme = trimmed[..<colon]
        guard let first = scheme.unicodeScalars.first, first.properties.isAlphabetic, first.isASCII else {
            return false
        }
        return scheme.unicodeScalars.allSatisfy {
            $0.isASCII && ($0.properties.isAlphabetic || ("0"..."9").contains($0) || "+-.".unicodeScalars.contains($0))
        }
    }

    // MARK: Links

    private func visitLink(_ element: XMLTag, _ context: Context, _ scope: Scope, ownIDs: [String]) throws {
        var context = context
        addAnchors(ownIDs, context, scope)
        guard let href = element.attribute("href"), context.link == nil else {
            try visitChildren(of: element, context, scope)
            return
        }
        let trimmed = href.trimmingCharacters(in: .whitespacesAndNewlines)
        let markedNoteRef =
            Self.tokens(element, "type", in: XMLNamespace.epub).contains("noteref")
            || Self.tokens(element, "role").contains("doc-noteref")

        func plain(_ reason: String) throws {
            report.add(.loss, .brokenLink, path: path, "\(reason): \(trimmed)")
            try visitChildren(of: element, context, scope)
        }

        if trimmed.isEmpty { return try visitChildren(of: element, context, scope) }
        if Self.hasScheme(trimmed) {
            let scheme = trimmed.prefix { $0 != ":" }.lowercased()
            guard ["http", "https", "mailto", "tel", "ftp"].contains(scheme) else {
                return try plain("unsupported link scheme")
            }
            linkSerial += 1
            context.link = LinkInfo(serial: linkSerial, target: .external(url: trimmed))
            return try visitChildren(of: element, context, scope)
        }
        let reference = ArchivePath.resolve(trimmed, from: path)
        guard let target = reference.path else {
            report.add(.warning, .unsafeReference, path: path, trimmed)
            return try visitChildren(of: element, context, scope)
        }
        guard let chapter = lookup.chapterIDs[target] else {
            return try plain("link to a file outside the reading order")
        }
        let fragment = reference.fragment.flatMap { $0.isEmpty ? nil : $0 }

        // A reference to a detached note of this chapter.
        if target == path, let fragment, let noteID = noteIDs[fragment] {
            let label = Self.visibleText(element)
            if !label.isEmpty {
                if scope.builder == nil { open(scope, context) }
                scope.builder?.pieces.append(.noteRef(label: label, target: .local(noteID)))
                for child in element.childElements { collectInlineIDs(child, context, scope) }
                return
            }
        }
        // A marked reference to another chapter keeps a qualified target. An unmarked one is an ordinary link.
        if markedNoteRef, target != path, let fragment {
            let label = Self.visibleText(element)
            if !label.isEmpty {
                if scope.builder == nil { open(scope, context) }
                scope.builder?.pieces.append(
                    .noteRef(label: label, target: .qualified(entry: chapter, anchor: fragment)))
                for child in element.childElements { collectInlineIDs(child, context, scope) }
                return
            }
            report.add(.warning, .emptyNoteLabel, path: path, trimmed)
        }
        linkSerial += 1
        context.link = LinkInfo(serial: linkSerial, target: .entry(chapter, anchor: fragment))
        try visitChildren(of: element, context, scope)
    }

    private func collectInlineIDs(_ element: XMLTag, _ context: Context, _ scope: Scope) {
        addAnchors(ids(of: element), context, scope)
        for child in element.childElements { collectInlineIDs(child, context, scope) }
    }

    // MARK: Notes

    private func convertNote(_ element: XMLTag, id: String, _ context: Context) throws {
        var noteContext = Context(language: context.language, treeLanguage: documentLanguage)
        noteContext.blockLanguage = context.language
        let scope = Scope()
        try visit(element, noteContext, scope, isNoteRoot: true)
        flush(scope, noteContext)
        finish(scope)
        notes[id] = scope.blocks
        if let fragment = element.attribute("id"), !fragment.isEmpty { register(fragment, .note(id)) }
    }

    // MARK: Text blocks

    /// Turns the collected pieces into a block, or hands their anchors to the next one when there is no text.
    private func flush(_ scope: Scope, _ context: Context) {
        guard let builder = scope.builder else { return }
        scope.builder = nil
        let pieces = Self.collapse(builder.pieces)
        let hasContent = pieces.contains {
            switch $0 {
            case .text, .noteRef: true
            default: false
            }
        }
        guard hasContent else {
            for case .anchor(let name) in pieces { scope.pending.append(name) }
            return
        }
        let inlines = makeInlines(pieces, blockLanguage: builder.language)
        let language = builder.language != builder.treeLanguage ? builder.language : nil
        switch builder.kind {
        case .paragraph: emit(.paragraph(inlines: inlines), language: language, scope)
        case .heading(let level): emit(.heading(level: level, inlines: inlines), language: language, scope)
        }
    }

    private func makeInlines(_ pieces: [Piece], blockLanguage: String?) -> [Inline] {
        var result: [Inline] = []
        var currentLink: (serial: Int, target: LinkTarget, runs: [TextRun])?

        func closeLink() {
            if let link = currentLink { result.append(.link(Link(target: link.target, runs: link.runs))) }
            currentLink = nil
        }
        func appendRun(_ run: TextRun) {
            if case .text(var last)? = result.last, last.marks == run.marks, last.language == run.language {
                last.text += run.text
                result[result.count - 1] = .text(last)
            } else {
                result.append(.text(run))
            }
        }

        for piece in pieces {
            switch piece {
            case .text(let text, let marks, let language, let link, _):
                let run = TextRun(text, language: language == blockLanguage ? nil : language, marks: marks)
                if let link {
                    if currentLink?.serial != link.serial {
                        closeLink()
                        currentLink = (link.serial, link.target, [])
                    }
                    var runs = currentLink?.runs ?? []
                    if var last = runs.last, last.marks == run.marks, last.language == run.language {
                        last.text += run.text
                        runs[runs.count - 1] = last
                    } else {
                        runs.append(run)
                    }
                    currentLink?.runs = runs
                } else {
                    closeLink()
                    appendRun(run)
                }
            case .anchor(let name):
                closeLink()
                if let id = issueAnchor([name]) { result.append(.anchor(id)) }
            case .noteRef(let label, let target):
                closeLink()
                result.append(.noteRef(NoteRef(label: label, target: target)))
            case .hardBreak:
                closeLink()
                result.append(.hardBreak)
            }
        }
        closeLink()
        return result
    }

    /// HTML white space: a run of ASCII white space is one space, with none at the start of a line or before a break.
    /// A no-break space and a soft hyphen are ordinary characters and stay as written.
    static func collapse(_ pieces: [Piece]) -> [Piece] {
        var result: [Piece] = []
        var atLineStart = true
        var lastWasSpace = false

        func trimTrailingSpace() {
            var index = result.count - 1
            while index >= 0 {
                switch result[index] {
                case .anchor:
                    index -= 1
                    continue
                case .text(let text, let marks, let language, let link, let preformatted):
                    guard !preformatted, text.hasSuffix(" ") else { return }
                    let trimmed = String(text.dropLast())
                    if trimmed.isEmpty {
                        result.remove(at: index)
                        index -= 1
                        continue
                    }
                    result[index] = .text(trimmed, marks: marks, language: language, link: link, preformatted: false)
                    return
                default:
                    return
                }
            }
        }

        for piece in pieces {
            switch piece {
            case .text(let text, let marks, let language, let link, let preformatted):
                if preformatted {
                    result.append(piece)
                    atLineStart = false
                    lastWasSpace = false
                    continue
                }
                var output = String.UnicodeScalarView()
                for scalar in text.unicodeScalars {
                    if isASCIIWhitespace(scalar) {
                        if atLineStart || lastWasSpace { continue }
                        output.append(" ")
                        lastWasSpace = true
                    } else {
                        output.append(scalar)
                        lastWasSpace = false
                        atLineStart = false
                    }
                }
                if !output.isEmpty {
                    result.append(
                        .text(String(output), marks: marks, language: language, link: link, preformatted: false))
                }
            case .hardBreak:
                trimTrailingSpace()
                result.append(piece)
                atLineStart = true
                lastWasSpace = false
            case .noteRef:
                result.append(piece)
                atLineStart = false
                lastWasSpace = false
            case .anchor:
                result.append(piece)
            }
        }
        trimTrailingSpace()
        // A line break at the end of a block shows nothing; one at the start is a blank line and stays.
        while case .hardBreak? = result.last { result.removeLast() }
        return result
    }
}
