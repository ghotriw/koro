import Foundation
import SwiftData
import Testing

@testable import Koro
@testable import KoroLibrary

@MainActor
struct ReaderActionsTests {
    private let context: ModelContext
    private let entry = Entry(title: "Entry", body: "alpha beta")
    private let actions = ReaderActions()

    init() throws {
        context = ModelContext(
            try ModelContainer(
                for: Schema(LibrarySchema.models), configurations: ModelConfiguration(isStoredInMemoryOnly: true)))
        context.insert(entry)
        entry.recordBodyIdentity()
        try context.save()
    }

    @Test func anAddedNoteIsConfirmed() throws {
        actions.addNote(
            quote: "beta", range: NSRange(location: 6, length: 4), in: entry.textIdentity, to: entry.id,
            context: context)

        let note = try #require(try context.fetch(FetchDescriptor<Note>()).first)
        #expect(note.quote == "beta" && note.range(in: entry.textIdentity) == NSRange(location: 6, length: 4))
        #expect(actions.toast?.text == "Added to Notes")
        #expect(actions.errorMessage == nil)
    }

    @Test func aNoteThatCannotBeStoredIsAnErrorAndNotConfirmed() throws {
        actions.addNote(
            quote: "beta", range: NSRange(location: 6, length: 4), in: entry.textIdentity, to: entry.id,
            context: context, save: { _ in throw CocoaError(.fileWriteOutOfSpace) })

        #expect(try context.fetch(FetchDescriptor<Note>()).isEmpty)
        #expect(actions.toast == nil)
        #expect(actions.errorMessage?.hasPrefix("The note could not be added") == true)
    }

    @Test func sharingOpensTheSheetOnceTheArchiveIsMade() async throws {
        actions.share(entry)
        #expect(actions.isExporting && !actions.isSharing)

        let deadline = ContinuousClock.now + .seconds(30)
        while actions.isExporting, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }

        #expect(actions.isSharing && !actions.isExporting && actions.errorMessage == nil)
        let archive = try #require(actions.exported.first)
        defer { try? FileManager.default.removeItem(at: archive.deletingLastPathComponent()) }
        #expect(archive.lastPathComponent == "Entry.zip")
        #expect(FileManager.default.fileExists(atPath: archive.path))
    }

    @Test func aTapOutsideANoteReferenceOpensNothing() {
        #expect(!actions.openNoteReference(at: 0, in: entry, context: context))
        #expect(actions.openedNote == nil)
    }
}
