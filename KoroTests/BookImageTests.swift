import BookImport
import Foundation
import SwiftData
import Testing

@testable import Koro
@testable import KoroLibrary

@MainActor
private func importedChapter(_ body: String) async throws -> (Entry, ImportedLibrary) {
    var epub = TestEPUB()
    epub.images = [("pic.png", [1, 2, 3])]
    epub.chapter("a.xhtml", body)
    let library = try ImportedLibrary()
    let folder = try await library.importBook(epub)
    return (try #require(folder.entries.inLibraryOrder().first), library)
}

private let imageChapter = """
    <p>Ünï 👋🏽 before<a epub:type="noteref" href="#f1">*</a> and<a epub:type="noteref" href="#f2">†</a> and<a epub:type="noteref" href="#f3">12</a>.</p>
    <img src="pic.png" alt="Map of the town"/>
    <p>After 👋🏽 the picture.</p>
    <img src="pic.png"/>
    <aside epub:type="footnote" id="f1"><p>Star.</p></aside>
    <aside epub:type="footnote" id="f2"><p>Dagger.</p></aside>
    <aside epub:type="footnote" id="f3"><p>Twelve.</p></aside>
    """

@MainActor
@Test func anImageShowsItsAltTextOrANeutralMarkWithoutChangingTheProjection() async throws {
    let (entry, library) = try await importedChapter(imageChapter)
    defer { library.cleanUp() }
    let projection = entry.projection
    let placements = entry.imagePlacements
    #expect(placements.map(\.label) == ["Map of the town", "Image"])

    let map = DisplayMap(placements, textLength: projection.text.utf16.count)
    let shown = map.decorate(NSAttributedString(string: projection.text)).string
    #expect(shown.contains("Map of the town") && shown.contains("Image"))
    // The projection holds none of it, and its hash is the identity import recorded.
    #expect(!projection.text.contains("Map of the town"))
    #expect(projection.identity == entry.textIdentity)
    #expect(entry.renderedTextLength == projection.text.utf16.count)
    // Reading order: the line sits between the paragraphs.
    let order = ["before", "Map of the town", "After", "Image"].compactMap {
        (shown as NSString).range(of: $0).location
    }
    #expect(order == order.sorted())
}

@MainActor
@Test func offsetsBeforeAndAfterAnImageKeepTheirMeaningThroughTheDisplay() async throws {
    let (entry, library) = try await importedChapter(imageChapter)
    defer { library.cleanUp() }
    let projection = entry.projection
    let text = projection.text as NSString
    let map = DisplayMap(entry.imagePlacements, textLength: text.length)
    let shown = map.decorate(NSAttributedString(string: projection.text)).string as NSString

    // Every projection offset survives the round trip.
    for offset in 0...text.length {
        #expect(map.projectionOffset(map.displayOffset(offset)) == offset)
    }
    // A range of text, before and after the image, covers the same characters when displayed.
    for word in ["Ünï 👋🏽", "before", "After 👋🏽 the"] {
        let range = text.range(of: word)
        #expect(range.location != NSNotFound)
        let displayed = map.display(range)
        #expect(shown.substring(with: displayed) == word)
        #expect(map.projection(displayed) == range)
    }
    // A selection that runs across an image line becomes projected text only.
    let across = NSRange(location: 0, length: shown.length)
    #expect(map.projection(across) == NSRange(location: 0, length: text.length))
    // A position inside an image line has no projection offset.
    let line = shown.range(of: "Map of the town")
    #expect(map.projectionOffset(line.location + 2) == nil)
    #expect(map.clampedProjectionOffset(line.location + 2) == map.projection(line).location)
}
