import CoreGraphics
import Testing

@testable import Koro

struct MasonryTests {
    @Test func aTileGoesIntoTheShortestColumn() {
        let placed = MasonryColumns(ratios: [1, 1.5, 1.5, 1], in: 320, minimum: 150, spacing: 20)
        #expect(placed.width == 150)
        #expect(placed.columns == [[0, 2], [1, 3]])
        #expect(placed.heights == [395, 395])
    }

    @Test func equalTilesKeepTheirOrderInRows() {
        let placed = MasonryColumns(ratios: Array(repeating: 1.5, count: 7), in: 500, minimum: 150, spacing: 16)
        #expect(placed.columns == [[0, 3, 6], [1, 4], [2, 5]])
    }

    @Test func aNarrowWindowHasOneColumn() {
        #expect(MasonryColumns(ratios: [1, 1], in: 100, minimum: 150, spacing: 16).columns == [[0, 1]])
    }
}
