import Foundation
import SwiftData
import Testing

@testable import KoroLibrary

@MainActor
@Suite(.temporaryLibrary) struct LibraryOrderTests {
    private func entry(_ id: String, sortOrder: Int, createdAt: TimeInterval) -> Entry {
        Entry(
            id: UUID(uuidString: id)!, title: id, body: "", createdAt: Date(timeIntervalSince1970: createdAt),
            sortOrder: sortOrder)
    }

    @Test func sortOrderComesFirstThenCreationDateThenIDText() {
        let a = entry("00000000-0000-0000-0000-00000000000A", sortOrder: 1, createdAt: 50)
        let b = entry("00000000-0000-0000-0000-00000000000B", sortOrder: 1, createdAt: 50)
        let c = entry("00000000-0000-0000-0000-00000000000C", sortOrder: 1, createdAt: 10)
        let d = entry("00000000-0000-0000-0000-00000000000D", sortOrder: 0, createdAt: 99)
        let e = entry("00000000-0000-0000-0000-00000000000E", sortOrder: 2, createdAt: 1)
        // The same sort order and date fall back to the ID text; a lower sort order beats an older date.
        #expect([e, b, a, d, c].inLibraryOrder().map(\.id) == [d, c, a, b, e].map(\.id))
        #expect([a, b, c, d, e].inLibraryOrder().map(\.id) == [d, c, a, b, e].map(\.id))
    }

    private func folder(_ name: String, active: TimeInterval, sortOrder: Int = 0) -> Folder {
        Folder(name: name, createdAt: Date(timeIntervalSince1970: active), sortOrder: sortOrder)
    }

    @Test func theFolderUsedOrAddedLastComesFirst() {
        let (old, new) = (folder("Old", active: 10), folder("New", active: 20))
        #expect([old, new].byLastActivity().map(\.name) == ["New", "Old"])

        old.noteActivity(now: Date(timeIntervalSince1970: 30))
        #expect([old, new].byLastActivity().map(\.name) == ["Old", "New"])
    }

    @Test func foldersOfOneDateKeepTheLibraryOrder() {
        let folders = [folder("B", active: 10, sortOrder: 1), folder("A", active: 10, sortOrder: 0)]
        #expect(folders.byLastActivity().map(\.name) == ["A", "B"])
    }

    @Test func theLaterActivityWinsBetweenDevices() {
        let folder = folder("Folder", active: 20)
        folder.mergeActivity(Date(timeIntervalSince1970: 10))
        #expect(folder.lastActivityAt == Date(timeIntervalSince1970: 20))
        folder.mergeActivity(Date(timeIntervalSince1970: 30))
        #expect(folder.lastActivityAt == Date(timeIntervalSince1970: 30))
    }

    @Test func addingAnEntryIsActivityAndRenamingIsNot() throws {
        let context = ModelContext(
            try ModelContainer(
                for: Schema(LibrarySchema.models),
                configurations: ModelConfiguration(isStoredInMemoryOnly: true)))
        let folder = folder("Folder", active: 20)
        context.insert(folder)
        try context.save()

        try LibraryCommands.change(folder, to: .init(name: "New", icon: "star", continuousPlayback: true), in: context)
        #expect(folder.lastActivityAt == Date(timeIntervalSince1970: 20))

        try LibraryCommands.add(Entry(title: "Entry", body: "text"), to: folder, in: context)
        #expect(folder.lastActivityAt > Date(timeIntervalSince1970: 20))
    }
}
