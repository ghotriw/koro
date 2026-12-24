import Testing

@testable import SpeechAlignment

@Test func checkpointedPathMatchesFullAcrossBlockBoundaries() throws {
    func matrix(_ values: [Float]) -> FeatureMatrix {
        FeatureMatrix(coefficients: values.flatMap { [0, $0] }, frameCount: values.count, dimension: 2)
    }
    let a = matrix([1, 2, 4, 5, 6, 7, 8, 9, 10])
    let b = matrix([1, 1, 2, 4, 4, 5, 6, 7, 8, 9, 10])
    for midpoint in [false, true] {
        func path(_ mode: String) throws -> [Int] {
            try alignDTW(a, b, radius: 3, blockRows: 3, midpointPath: midpoint, memoryMode: mode, progress: { _ in })
        }
        #expect(try path("checkpointed") == path("full"))
    }
}
