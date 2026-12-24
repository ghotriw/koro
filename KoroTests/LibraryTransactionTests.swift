import Foundation
import SwiftData
import Testing

@testable import Koro
@testable import KoroLibrary

@MainActor
@Suite struct LibraryTransactionTests {
    private struct Failure: Error {}

    private let container: ModelContainer
    private let context: ModelContext
    private let entry: Entry
    private let files: [URL]
    private var old: URL { files[0] }
    private var new: URL { files[1] }

    init() throws {
        container = try ModelContainer(
            for: Schema(LibrarySchema.models), configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        context = ModelContext(container)
        context.autosaveEnabled = false
        entry = Entry(title: "Before", body: "body")
        context.insert(entry)
        try context.save()
        files = (0..<2).map { _ in URL.temporaryDirectory.appending(path: UUID().uuidString) }
        try Data("old".utf8).write(to: old)
    }

    private func cleanUp() { files.forEach { try? FileManager.default.removeItem(at: $0) } }

    private func storedTitles() throws -> [String] {
        try ModelContext(container).fetch(FetchDescriptor<Entry>()).map(\.title)
    }

    /// Counts what the player is told about the entry while `work` runs.
    private func announcements(_ work: () throws -> Void) rethrows -> Int {
        var count = 0
        let id = entry.id
        let token = NotificationCenter.default.addObserver(for: AudioLibrary.Change.self) { change in
            if change.entryID == id { count += 1 }
        }
        defer { NotificationCenter.default.removeObserver(token) }
        try work()
        return count
    }

    /// Changes the entry and both files.
    private func change(_ transaction: LibraryTransaction) throws {
        entry.title = "After"
        try Data("new".utf8).write(to: new)
        transaction.adds(new)
        transaction.discards(old)
        transaction.announces(AudioLibrary.Change(entryID: entry.id, kind: .installed))
    }

    @Test func aStoredChangeRemovesTheReplacedFileAndIsAnnounced() throws {
        defer { cleanUp() }
        let count = try announcements { try LibraryTransaction.run(in: context) { try change($0) } }

        #expect(count == 1)
        #expect(try storedTitles() == ["After"])
        #expect(!FileManager.default.fileExists(atPath: old.path))
        #expect(try Data(contentsOf: new) == Data("new".utf8))
    }

    /// What is pending may be another screen's edit: it is not this change's to discard.
    @Test func whenThePendingChangesCannotBeSavedTheyStayAndNothingElseHappens() throws {
        defer { cleanUp() }
        entry.title = "Pending"
        var ran = false

        #expect(throws: Failure.self) {
            try LibraryTransaction.run(in: context, save: { _ in throw Failure() }) { _ in ran = true }
        }

        #expect(!ran)
        #expect(entry.title == "Pending" && context.hasChanges)
        try context.save()
        #expect(try storedTitles() == ["Pending"])
    }

    @Test(arguments: [false, true]) func aChangeThatFailsIsUndoneWithItsFiles(inTheSave: Bool) throws {
        defer { cleanUp() }
        entry.title = "Pending"
        var saves = 0

        let count = announcements {
            #expect(throws: Failure.self) {
                try LibraryTransaction.run(
                    in: context,
                    save: {
                        saves += 1
                        if saves == 2 { throw Failure() }
                        try $0.save()
                    }
                ) {
                    try change($0)
                    if !inTheSave { throw Failure() }
                }
            }
        }

        #expect(count == 0)
        #expect(saves == (inTheSave ? 2 : 1))
        #expect(entry.title == "Pending" && !context.hasChanges)
        #expect(try storedTitles() == ["Pending"])
        #expect(try Data(contentsOf: old) == Data("old".utf8))
        #expect(!FileManager.default.fileExists(atPath: new.path))
    }
}
