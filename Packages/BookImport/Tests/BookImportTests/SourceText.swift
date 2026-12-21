import Foundation
import Testing

@testable import BookImport

/// The check behind "no text is lost or duplicated compared with the spine": the visible text of a source document,
/// read by a walk of its own, against the text the importer kept. Only ASCII white space is dropped from both sides, so
/// no-break spaces count. Soft hyphens are ignored: the importer removes them.
enum SourceText {
    /// The characters a reader sees in a source document, in order, without ASCII white space.
    static func visible(_ data: Data, path: String = "source") throws -> [Character] {
        let root = try XMLTree.parse(data, path: path, maxDepth: 256, xhtmlEntities: true)
        var result: [Character] = []
        let skipped: Set<String> = ["head", "script", "style", "template", "title"]
        func walk(_ element: XMLTag) {
            if skipped.contains(element.name) || XHTMLConverter.isHidden(element) { return }
            for child in element.children {
                switch child {
                case .text(let text):
                    result += text.unicodeScalars.filter { !isASCIIWhitespace($0) && $0 != "\u{00AD}" }.map(
                        Character.init)
                case .element(let inner): walk(inner)
                }
            }
        }
        walk(root)
        return result
    }

    /// The characters of a chapter: the main flow without generated list labels, then every note.
    static func imported(_ chapter: Chapter) throws -> (main: [Character], notes: [Character]) {
        func characters(_ projection: TextProjection, dropLabels: Bool) -> [Character] {
            var units = Array(projection.text.utf16)
            if dropLabels {
                for label in projection.inlines where label.kind == .listLabel {
                    for index in label.range.location..<label.range.upperBound { units[index] = 0 }
                }
            }
            return String(decoding: units.filter { $0 != 0 }, as: UTF16.self).unicodeScalars
                .filter { !isASCIIWhitespace($0) }.map(Character.init)
        }
        let main = characters(try chapter.document.projection(), dropLabels: true)
        var notes: [Character] = []
        for id in chapter.document.notes.keys.sorted() {
            notes += characters(try chapter.document.projection(of: .note(id)), dropLabels: true)
        }
        return (main, notes)
    }

    /// The characters of all chapters made from one source document, in order. A note copied to several of them counts
    /// once.
    static func imported(_ chapters: [Chapter]) throws -> (main: [Character], notes: [Character]) {
        var main: [Character] = []
        var notes: [Character] = []
        var seen: Set<String> = []
        for var chapter in chapters {
            chapter.document.notes = chapter.document.notes.filter { seen.insert($0.key).inserted }
            let part = try imported(chapter)
            main += part.main
            notes += part.notes
        }
        return (main, notes)
    }

    /// Fails when a document's text differs from its chapters'. Without detached notes the order must match too.
    static func expectNoLossOrDuplication(
        _ book: BookDocument, sources: [String: Data], sourceLocation: SourceLocation = #_sourceLocation
    ) throws {
        let paths = Dictionary(book.sourceReferences.map { ($0.chapter, $0.path) }) { first, _ in first }
        for (path, chapters) in Dictionary(grouping: book.chapters, by: { paths[$0.id] ?? "" }) {
            guard let data = sources[path] else { continue }
            let source = try visible(data, path: path)
            let (main, notes) = try imported(chapters)
            if notes.isEmpty {
                #expect(String(main) == String(source), "\(path)", sourceLocation: sourceLocation)
            } else {
                #expect(
                    String((main + notes).sorted()) == String(source.sorted()), "\(path)",
                    sourceLocation: sourceLocation)
            }
        }
    }
}

/// The source documents of a built EPUB by archive path, for `expectNoLossOrDuplication`.
extension EPUBBuilder {
    func sources() -> [String: Data] {
        let prefix = opfDirectory.isEmpty ? "" : opfDirectory + "/"
        var result: [String: Data] = [:]
        for item in items where item.mediaType == "application/xhtml+xml" { result[prefix + item.href] = item.data }
        return result
    }
}
