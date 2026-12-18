import Foundation
import Testing

@testable import BookImport

/// Imports real books and prints what came out. Skipped unless `KORO_EPUB_PATH` names an EPUB file or a folder of
/// them. Books never enter the repository.
///
///     KORO_EPUB_PATH=~/Books/novel.epub swift test --package-path Packages/BookImport --filter RealBookReport
///
/// The report lists, per book, the chapters with their text lengths, whether each chapter's text equals its spine
/// document's visible text, the losses and warnings the importer recorded, and the errors. A chapter whose text
/// differs from its source fails the test; an import error does not (a book may be protected), it is printed.
@Suite struct RealBookReport {
    static let path = ProcessInfo.processInfo.environment["KORO_EPUB_PATH"]

    @Test(.enabled(if: RealBookReport.path != nil, "set KORO_EPUB_PATH to an EPUB file or a folder of EPUB files"))
    func importsAndReports() throws {
        let root = URL(fileURLWithPath: (Self.path! as NSString).expandingTildeInPath)
        var books: [URL] = []
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: root.path, isDirectory: &isDirectory) else {
            Issue.record("KORO_EPUB_PATH does not exist: \(root.path)")
            return
        }
        if isDirectory.boolValue {
            let enumerator = FileManager.default.enumerator(
                at: root, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])
            while let url = enumerator?.nextObject() as? URL {
                if url.pathExtension.lowercased() == "epub" { books.append(url) }
            }
            books.sort { $0.path < $1.path }
        } else {
            books = [root]
        }
        print("BOOK IMPORT REPORT: \(books.count) file(s), importer version \(EPUBImporter.importerVersion)")

        for url in books {
            print("\n=== \(url.lastPathComponent)")
            let started = Date()
            do {
                let result = try EPUBImporter.importBook(at: url)
                let seconds = Date().timeIntervalSince(started)
                try describe(result, url: url, seconds: seconds)
            } catch {
                print("ERROR: \(error.localizedDescription)")
                print("       \(error)")
            }
        }
    }

    private func describe(_ result: ImportResult, url: URL, seconds: TimeInterval) throws {
        let book = result.book
        print("title: \(book.metadata.title) | language: \(book.metadata.language ?? "-")")
        print("credits: \(book.metadata.credits.map { "\($0.name) (\($0.role))" }.joined(separator: "; "))")
        func count(_ items: [ContentsItem]) -> (items: Int, depth: Int) {
            items.reduce((0, items.isEmpty ? 0 : 1)) { partial, item in
                let inner = count(item.children)
                return (partial.0 + 1 + inner.items, max(partial.1, 1 + inner.depth))
            }
        }
        let contents = count(book.contents)
        print(
            "chapters: \(book.chapters.count) | contents: \(contents.items) items, depth \(contents.depth) | resources: \(book.resources.count) (\(book.resources.reduce(0) { $0 + $1.data.count } / 1024) KiB) | cover: \(book.cover ?? "none") | \(String(format: "%.2f", seconds)) s"
        )
        let structural = book.issues()
        print("structural issues: \(structural.isEmpty ? "none" : "\(structural.count)")")
        for issue in structural.prefix(20) { print("  ! \(issue)") }
        #expect(structural.isEmpty, "\(url.lastPathComponent) has structural issues")

        // The source side, read independently of the importer's conversion.
        let archive = try EPUBArchive(url: url, limits: .default)
        var ignored = ImportReport()
        _ = try EPUBPackageReader.read(archive, report: &ignored)

        print(
            "\nchapter  chars  notes  blocks  kept  source  title / path   (kept and source count characters without ASCII white space)"
        )
        var mismatches = 0
        var totalChars = 0
        for (chapter, stats) in zip(book.chapters, result.report.chapters) {
            let source = try SourceText.visible(try archive.read(stats.path), path: stats.path)
            let (main, notes) = try SourceText.imported(chapter)
            let same: Bool
            if notes.isEmpty {
                same = main == source
            } else {
                same = (main + notes).sorted() == source.sorted()
            }
            if !same { mismatches += 1 }
            totalChars += stats.textLength
            let flag = same ? "  " : "!!"
            print(
                "\(flag)\(chapter.id.padding(toLength: 6, withPad: " ", startingAt: 0)) \(pad(stats.textLength)) \(pad(stats.notesLength)) \(pad(stats.blockCount)) \(pad(main.count + notes.count)) \(pad(source.count)) \(chapter.title ?? "(untitled)") [\(stats.path)]\(chapter.isPrimary ? "" : " (non-linear)")"
            )
            if !same { print("      \(firstDifference(main + notes, source))") }
            #expect(same, "\(url.lastPathComponent): \(stats.path) differs from its source")
        }
        print("total text: \(totalChars) UTF-16 units | chapters whose text differs from the spine: \(mismatches)")

        print("\nlosses and warnings (all chapters):")
        var summary: [String: Int] = [:]
        for issue in result.report.issues {
            summary["\(issue.severity.rawValue) \(issue.kind.rawValue): \(issue.detail)", default: 0] += issue.count
        }
        if summary.isEmpty { print("  none") }
        for (key, value) in summary.sorted(by: { $0.key < $1.key }) { print("  \(key) ×\(value)") }
        print("\nissues by file (first 40):")
        for issue in result.report.issues.filter({ $0.severity != .note }).prefix(40) {
            print(
                "  [\(issue.severity.rawValue)] \(issue.kind.rawValue) \(issue.path ?? "-"): \(issue.detail) ×\(issue.count)"
            )
        }
    }

    private func pad(_ value: Int) -> String { String(value).leftPadded(to: 6) }

    private func firstDifference(_ imported: [Character], _ source: [Character]) -> String {
        let limit = min(imported.count, source.count)
        var index = 0
        while index < limit, imported[index] == source[index] { index += 1 }
        func excerpt(_ characters: [Character]) -> String {
            String(characters[max(0, index - 20)..<min(characters.count, index + 30)])
        }
        return
            "first difference at \(index): imported «\(excerpt(imported))» source «\(excerpt(source))» (imported \(imported.count), source \(source.count))"
    }
}

extension String {
    fileprivate func leftPadded(to length: Int) -> String {
        count >= length ? self : String(repeating: " ", count: length - count) + self
    }
}
