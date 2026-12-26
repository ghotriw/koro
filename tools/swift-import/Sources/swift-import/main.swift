// What koro-swift makes of a book, in the lines of `koro-cli import --dump`.
//
//     swift-import FOLDER BOOK...    writes FOLDER/<name of the book>.txt for each

import BookImport
import Foundation

func dash(_ value: String?) -> String { value ?? "-" }

func dump(_ result: ImportResult) throws -> String {
    var lines: [String] = []
    let book = result.book
    lines.append("title \(book.metadata.title)")
    lines.append("language \(dash(book.metadata.language))")
    for credit in book.metadata.credits { lines.append("credit \(credit.role) \(credit.name)") }
    lines.append("cover \(dash(book.cover))")
    lines.append("file \(book.source.fileHash)")
    func contents(_ items: [ContentsItem], _ depth: Int) {
        for item in items {
            let target = item.target.map { "\($0.chapter)#\(dash($0.anchor))" }
            lines.append("contents \(depth) \(dash(target)) \(item.label)")
            contents(item.children, depth + 1)
        }
    }
    contents(book.contents, 0)
    for resource in book.resources {
        lines.append("resource \(resource.id) \(resource.mediaType) \(resource.hash) \(resource.path)")
    }
    for chapter in book.chapters {
        lines.append("chapter \(chapter.id) \(chapter.isPrimary) \(dash(chapter.title))")
        lines.append("document " + String(decoding: try DocumentCodec.encode(chapter.document), as: UTF8.self))
        for scope in chapter.document.scopes {
            let projection = try chapter.document.projection(of: scope)
            var line = "text \(projection.text.utf16.count) \(projection.textHash) |"
            func range(_ path: NodePath, _ kind: String, _ range: UTF16Range) {
                line += " \(path.map(String.init).joined(separator: ".")) \(kind) \(range.location) \(range.upperBound)"
            }
            for block in projection.blocks { range(block.path, block.kind.rawValue, block.range) }
            for inline in projection.inlines {
                let marks = inline.marks.sorted().map { $0 == .emphasis ? "+e" : "+s" }.joined()
                range(inline.path, inline.kind.rawValue + marks, inline.range)
            }
            for (id, offset) in projection.anchors.sorted(by: { $0.key < $1.key }) { line += " \(id)=\(offset)" }
            lines.append(line)
        }
    }
    for reference in book.sourceReferences {
        lines.append(
            "reference \(reference.path) \(dash(reference.fragment)) \(reference.chapter) \(dash(reference.anchor)) \(dash(reference.note))"
        )
    }
    for issue in result.report.issues {
        lines.append(
            "issue \(issue.severity.rawValue) \(issue.kind.rawValue) \(dash(issue.path)) \(issue.count) \(issue.detail)")
    }
    return lines.joined(separator: "\n") + "\n"
}

let folder = URL(fileURLWithPath: CommandLine.arguments[1])
for path in CommandLine.arguments.dropFirst(2) {
    let url = URL(fileURLWithPath: path)
    let output = folder.appending(path: url.lastPathComponent + ".txt")
    do {
        try Data(try dump(try EPUBImporter.importBook(at: url)).utf8).write(to: output)
    } catch {
        try Data("error \(error.localizedDescription)\n".utf8).write(to: output)
    }
}
