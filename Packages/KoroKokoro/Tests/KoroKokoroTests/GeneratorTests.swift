import Testing
@testable import KokoroPipeline

@Test func shorterClipsReuseTheLoadedHybridWithoutChangingTheShortClipPath() {
    let loaded = FoldGeometry(rows: 3, core: 224, halo: 8)
    #expect(HybridGenerator.canReuse(loaded, bucketSec: 7, xPreFrames: 422))
    #expect(HybridGenerator.canReuse(loaded, bucketSec: 10, xPreFrames: 672))
    #expect(!HybridGenerator.canReuse(loaded, bucketSec: 10, xPreFrames: 674))
    #expect(!HybridGenerator.canReuse(loaded, bucketSec: 3, xPreFrames: 200))
}
