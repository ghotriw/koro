import BookImport
import Foundation
import KoroLibrary

// Kept apart from `ImageDisplay` and `ReaderBlockStyle`, which `test/Reader` compiles without the SwiftData models.

nonisolated extension Entry {
    /// The image blocks of the chapter in reading order, with their alternative text. Empty for other entries and for
    /// a chapter that cannot be read.
    var imagePlacements: [ImagePlacement] {
        guard contentKind == .document, let document = try? chapterDocument() else { return [] }
        return document.imagePlacements(in: projection)
    }

    /// Presentation of a document entry's blocks; empty for Markdown and for a document that cannot be read.
    /// Cached by document hash like the projection.
    var readerBlockStyles: [ReaderBlockStyle] {
        guard contentKind == .document, let hash = documentHash, let document = try? chapterDocument() else {
            return []
        }
        // The reader's cached projection: building another one would double the first opening of a long chapter.
        return ReaderBlockStyleCache.shared.styles(for: hash) {
            ReaderBlockStyle.make(document: document, projection: projection)
        }
    }
}
