import Foundation
import SwiftData

nonisolated extension Folder {
    /// The folder holds an imported book: it has a manifest. Protection of its structure follows this, whatever
    /// the folder's kind (decision 9 of docs/books-library.md).
    public var hasImportedBook: Bool { bookManifest != nil }

    /// Adding, removing, reordering and moving single chapters are hidden. Renaming, the cover, continuous
    /// playback and deleting the whole folder stay.
    public var protectsStructure: Bool { hasImportedBook }
}

nonisolated extension Entry {
    /// A chapter document is read-only everywhere: no editing, no copying of Markdown, no new text.
    public var isReadOnly: Bool { contentKind == .document }

    /// The entry is a chapter of an imported book.
    public var isInImportedBook: Bool { folder?.hasImportedBook == true }
}
