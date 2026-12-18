import Foundation
import SwiftData

// Temporary models with the Entry fields the measurement needs. Not the app's Entry.

/// A: the document is an ordinary `Data` property.
@Model
final class EntryA {
    var id: UUID = UUID()
    var title: String = ""
    var sortOrder: Int = 0
    var renderedTextLength: Int = 0
    var documentHash: String = ""
    var document: Data = Data()

    init(id: UUID, title: String, sortOrder: Int, renderedTextLength: Int, documentHash: String, document: Data) {
        self.id = id
        self.title = title
        self.sortOrder = sortOrder
        self.renderedTextLength = renderedTextLength
        self.documentHash = documentHash
        self.document = document
    }
}

/// B: the same, with `.externalStorage`.
@Model
final class EntryB {
    var id: UUID = UUID()
    var title: String = ""
    var sortOrder: Int = 0
    var renderedTextLength: Int = 0
    var documentHash: String = ""
    @Attribute(.externalStorage) var document: Data = Data()

    init(id: UUID, title: String, sortOrder: Int, renderedTextLength: Int, documentHash: String, document: Data) {
        self.id = id
        self.title = title
        self.sortOrder = sortOrder
        self.renderedTextLength = renderedTextLength
        self.documentHash = documentHash
        self.document = document
    }
}

/// C: one file per chapter next to the store; the model keeps only the relative path and the hash.
@Model
final class EntryC {
    var id: UUID = UUID()
    var title: String = ""
    var sortOrder: Int = 0
    var renderedTextLength: Int = 0
    var documentHash: String = ""
    var documentPath: String = ""

    init(id: UUID, title: String, sortOrder: Int, renderedTextLength: Int, documentHash: String, documentPath: String) {
        self.id = id
        self.title = title
        self.sortOrder = sortOrder
        self.renderedTextLength = renderedTextLength
        self.documentHash = documentHash
        self.documentPath = documentPath
    }
}

/// D: the document in a model of its own, reached through a to-one relationship. A list fetches only `EntryD`.
@Model
final class EntryD {
    var id: UUID = UUID()
    var title: String = ""
    var sortOrder: Int = 0
    var renderedTextLength: Int = 0
    var documentHash: String = ""
    @Relationship(deleteRule: .cascade, inverse: \ChapterContentD.entry) var content: ChapterContentD?

    init(id: UUID, title: String, sortOrder: Int, renderedTextLength: Int, documentHash: String) {
        self.id = id
        self.title = title
        self.sortOrder = sortOrder
        self.renderedTextLength = renderedTextLength
        self.documentHash = documentHash
    }
}

@Model
final class ChapterContentD {
    var document: Data = Data()
    var entry: EntryD?

    init(document: Data) { self.document = document }
}
