import Foundation
import Testing

@testable import BookImport

@Suite struct ResourceWritingTests {
    private func directory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func importedImage() throws -> (ImportResult, Resource) {
        var epub = EPUBBuilder()
        epub.image("cover.png", bytes: [1, 2, 3, 4])
        epub.chapter("a.xhtml", "<p>Text.</p><img src=\"cover.png\" alt=\"A\"/>")
        let result = try importChecked(epub)
        return (result, try #require(result.book.resources.first))
    }

    @Test func writesAResourceToAFileNamedByItsHash() throws {
        let (result, resource) = try importedImage()
        let target = try directory()
        defer { try? FileManager.default.removeItem(at: target) }
        let url = try result.archive.write(resource, to: target)
        #expect(url.lastPathComponent == resource.hash)
        #expect(try Data(contentsOf: url) == Data([1, 2, 3, 4]))
        // No half-written file stays beside it.
        #expect(try FileManager.default.contentsOfDirectory(atPath: target.path) == [resource.hash])
    }

    @Test func refusesAndRemovesAFileWhoseBytesDifferFromTheHash() throws {
        let (result, resource) = try importedImage()
        var tampered = resource
        tampered.hash = String(repeating: "0", count: 64)
        let target = try directory()
        defer { try? FileManager.default.removeItem(at: target) }
        #expect(throws: ImportError.resourceHashMismatch(resource.path)) {
            try result.archive.write(tampered, to: target)
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: target.path).isEmpty)
    }

    @Test func keepsAnExistingResourceFile() throws {
        let (result, resource) = try importedImage()
        let target = try directory()
        defer { try? FileManager.default.removeItem(at: target) }
        let existing = target.appending(path: resource.hash)
        try Data([9]).write(to: existing)
        try result.archive.write(resource, to: target)
        #expect(try Data(contentsOf: existing) == Data([9]))
    }

    @Test func stopsWhenTheImportingTaskIsCancelled() async throws {
        var epub = EPUBBuilder()
        epub.chapter("a.xhtml", "<p>One.</p>")
        epub.chapter("b.xhtml", "<p>Two.</p>")
        let url = try epub.build()
        let task = Task.detached { () throws -> ImportResult in
            while !Task.isCancelled { await Task.yield() }
            return try EPUBImporter.importBook(at: url)
        }
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
    }

    @Test func reportsTheShareOfChaptersConverted() throws {
        var epub = EPUBBuilder()
        for name in ["a", "b", "c", "d"] { epub.chapter("\(name).xhtml", "<p>\(name)</p>") }
        let seen = Seen()
        _ = try EPUBImporter.importBook(at: try epub.build()) { seen.add($0) }
        #expect(seen.values == [0, 0.25, 0.5, 0.75])
    }
}

private final class Seen: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [Double] = []
    func add(_ value: Double) {
        lock.lock()
        stored.append(value)
        lock.unlock()
    }
    var values: [Double] {
        lock.lock()
        defer { lock.unlock() }
        return stored
    }
}

@Suite struct DocumentReferenceTests {
    @Test func replacesChapterIDsInLinksAndNoteReferencesOnly() {
        let document = ChapterDocument(
            blocks: [
                para(
                    t("See "), .link(Link(target: .entry("c2", anchor: "a1"), runs: [TextRun("there")])),
                    noteRef("1", .qualified(entry: "c3", anchor: "n")),
                    noteRef("2", .local("n1")),
                    .link(Link(target: .anchor("a9"), runs: [TextRun("here")]))),
                quotation(para(.link(Link(target: .entry("c9", anchor: nil), runs: [TextRun("x")])))),
            ])
        let mapped = document.replacingChapterIDs(["c2": "E2", "c3": "E3"])
        var targets: [String] = []
        mapped.forEachTarget { target in
            switch target {
            case .entry(let id, let anchor): targets.append("entry \(id) \(anchor ?? "-")")
            case .qualified(let id, let anchor): targets.append("qualified \(id) \(anchor)")
            case .anchor(let id): targets.append("anchor \(id)")
            case .local(let id): targets.append("local \(id)")
            case .external(let url): targets.append("external \(url)")
            }
        }
        #expect(targets == ["entry E2 a1", "qualified E3 n", "local n1", "anchor a9", "entry c9 -"])
    }

    @Test func findsTheNoteReferenceAtAProjectedPathInsideContainers() throws {
        let ref = NoteRef(label: "7", target: .local("n7"))
        let document = ChapterDocument(
            blocks: [
                para("First."),
                list(ordered: true, item(para("Item")), item(para("Two"), quotation(para(t("Q "), .noteRef(ref))))),
            ])
        let projection = try document.projection()
        let inline = try #require(projection.inlines.first { $0.kind == .noteRef })
        #expect(document.noteRef(at: inline.path) == ref)
        #expect(document.noteRef(at: [0, 0]) == nil)
        #expect(document.noteRef(at: [9]) == nil)
    }
}
