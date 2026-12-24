import Foundation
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
}
