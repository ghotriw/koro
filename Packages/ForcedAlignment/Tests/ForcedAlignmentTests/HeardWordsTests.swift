import Foundation
import Testing

@testable import ForcedAlignment

private func anchors(
    _ text: String, _ heard: [HeardWord], ignoring: [Range<Double>] = []
) throws -> (anchors: [HeardAnchor], share: Double) {
    let list = words(text)
    return try heardAnchors(
        list, rows: list.indices.map { $0 * 10 }, heard: heard, ignoring: ignoring)
}

private func heard(_ text: String, from start: Double = 0) -> [HeardWord] {
    text.split(separator: " ").enumerated().map {
        HeardWord(text: String($0.element), start: start + Double($0.offset), end: start + Double($0.offset) + 1)
    }
}

@Test func onlyRunsOfThreeEqualWordsAreTrusted() throws {
    let pairs = try matchingRuns(
        ["a", "b", "x", "c", "d", "e", "f"], ["a", "b", "y", "c", "d", "e", "f"], minimum: 3)
    #expect(pairs.map(\.0) == [3, 4, 5, 6])
    #expect(pairs.map(\.1) == [3, 4, 5, 6])
}

@Test func matchedRunsKeepTheirOrderInBothTexts() throws {
    // The longest run wins, and a run that would cross it is left out.
    let pairs = try matchingRuns(
        ["one", "two", "three", "a", "b", "c", "d"], ["a", "b", "c", "d", "one", "two", "three"], minimum: 3)
    #expect(pairs.map(\.0) == [3, 4, 5, 6])
    #expect(pairs.map(\.1) == [0, 1, 2, 3])
}

@Test func heardWordsMatchWhateverTheirCaseApostropheAndPunctuation() throws {
    let result = try anchors("Don’t stop, Zoë said", heard("don't Stop zoë SAID."))
    #expect(result.share == 1)
    #expect(result.anchors.map(\.row) == [0, 10, 20, 30])
}

@Test func wordsHeardTogetherGiveNoTimeOfTheirOwn() throws {
    let result = try anchors(
        "we are here now", [HeardWord(text: "we are", start: 0, end: 2), HeardWord(text: "here now", start: 2, end: 4)])
    #expect(result.share == 1)
    #expect(result.anchors.isEmpty)
}

@Test func wordsHeardInAnIgnoredPartAreLeftOut() throws {
    let result = try anchors(
        "one two three", heard("one two three one two three"),
        ignoring: [3..<6])
    #expect(result.anchors.map(\.start) == [0, 1, 2])
}

@Test func wordsWithImpossibleTimesAreLeftOutAndTheOthersStillHelp() throws {
    let wrong = [
        HeardWord(text: "x", start: .nan, end: .nan), HeardWord(text: "x", start: 0, end: .infinity),
        HeardWord(text: "x", start: 1e300, end: 1e300), HeardWord(text: "x", start: -1, end: 1),
        HeardWord(text: "x", start: 2, end: 1), HeardWord(text: "x", start: 50, end: 51),
    ]
    let list = words("one two three")
    let result = try heardAnchors(
        list, rows: [0, 10, 20], heard: heard("one two") + wrong + heard("three", from: 2), seconds: 5, ignoring: [])
    #expect(result.anchors.map(\.start) == [0, 1, 2])
}

@Test func anAnchorLimitsTheRowsBeforeAndAfterIt() {
    let band = corridor([HeardAnchor(row: 5, start: 1, end: 1.5)], rows: 10, sourceFrames: 400)
    #expect(band.lower == [0, 0, 0, 0, 0, 80, 80, 80, 80, 80])
    #expect(band.upper == [150, 150, 150, 150, 150, 150, 399, 399, 399, 399])
}

@Test func everyBandCanBeCrossed() {
    // Anchors far apart, out of order and past the end: neighbouring rows still touch.
    let anchors = [(2, 9.0, 9.1), (3, 1.0, 1.2), (6, 2.0, 2.1), (8, 50.0, 60.0)].map {
        HeardAnchor(row: $0.0, start: $0.1, end: $0.2)
    }
    let band = corridor(anchors, rows: 12, sourceFrames: 1000)
    let coarse = band.coarser(by: 8, rows: 2, sourceFrames: 125)
    let narrow = band.narrowed(to: (0..<12).map { $0 * 90 }, radius: 3, sourceFrames: 1000)
    for (band, frames) in [(band, 1000), (coarse, 125), (narrow, 1000)] {
        #expect(band.lower.first == 0 && band.upper.last == frames - 1)
        for row in band.lower.indices {
            #expect(band.lower[row] <= band.upper[row])
            guard row > 0 else { continue }
            #expect(band.lower[row] >= band.lower[row - 1] && band.upper[row] >= band.upper[row - 1])
            #expect(band.lower[row] <= band.upper[row - 1] + 1)
        }
    }
}

@Test func aBandAsWideAsTheSoundChangesNothing() throws {
    func matrix(_ count: Int, _ value: (Int) -> Float) -> FeatureMatrix {
        FeatureMatrix(coefficients: (0..<count).flatMap { [0, value($0)] }, frameCount: count, dimension: 2)
    }
    let a = matrix(40) { sin(Float($0) / 3) }
    let b = matrix(60) { sin(Float($0) / 4.5) }
    let whole = SearchBand(
        lower: [Int](repeating: 0, count: 40), upper: [Int](repeating: 59, count: 40), sourceFrames: 60)
    let limited = try dtwCheckpointed(a, b, band: whole, blockRows: 7, progress: { _ in })
    let full = try alignDTW(a, b, radius: 60, blockRows: 7, memoryMode: "full", progress: { _ in })
    #expect(limited == full)
    // Blocks as small as one row, or a few.
    for cells in [1, 60, 200] {
        #expect(try dtwCheckpointed(a, b, band: whole, blockRows: 7, blockCells: cells, progress: { _ in }) == full)
    }
}

private final class Messages: @unchecked Sendable {
    private let lock = NSLock()
    private var list: [String] = []
    func add(_ message: String) { lock.withLock { list.append(message) } }
    var all: [String] { lock.withLock { list } }
}

@Test func aFewVeryWideRowsNeedLittleMemory() throws {
    func silence(_ count: Int) -> FeatureMatrix {
        FeatureMatrix(coefficients: [Float](repeating: 0, count: count * 2), frameCount: count, dimension: 2)
    }
    // Half an hour the text does not have, between two of 8000 rows.
    let extra = 180_000
    let band = SearchBand(
        lower: (0..<8000).map { $0 < 4002 ? max(0, $0 - 50) : $0 + extra - 50 },
        upper: (0..<8000).map { $0 < 4000 ? $0 : $0 + extra }, sourceFrames: 8000 + extra)
    let messages = Messages()
    _ = try dtwCheckpointed(silence(8000), silence(8000 + extra), band: band, blockRows: 6000) {
        if case .diagnostic(let message) = $0 { messages.add(message) }
    }
    // It was 270 MiB, as if every row of a block were as wide.
    let size = try #require(messages.all.joined().firstMatch(of: /backpointers ≤([\d.]+) MiB/)?.1)
    #expect(try #require(Double(size)) < 1)
}

@Test func aLimitTakesFromTheWidestRowsOnly() {
    // Ten narrow rows, ten as wide as 1000 frames, ten narrow ones.
    let band = SearchBand(
        lower: (0..<30).map { $0 < 20 ? max(0, $0 - 5) : $0 + 1000 }, upper: (0..<30).map { $0 < 10 ? $0 : $0 + 1005 },
        sourceFrames: 1035)
    let line = (0..<30).map { $0 < 10 ? $0 : $0 < 20 ? 10 + ($0 - 10) * 100 : $0 + 1000 }
    #expect(band.limited(to: band.cellCount, around: line, sourceFrames: 1035) == band)
    let limited = band.limited(to: 5000, around: line, sourceFrames: 1035)
    #expect(limited.cellCount <= 5000 && limited.cellCount > 3000)
    for row in 0..<30 {
        #expect(limited.lower[row] >= band.lower[row] && limited.upper[row] <= band.upper[row])
        if !(9...20).contains(row) {
            #expect(limited.lower[row] == band.lower[row] && limited.upper[row] == band.upper[row])
        }
    }
}

@Test func aNarrowRowStaysWholeWhereverItsCenterIs() {
    // Three narrow rows, ten wide ones, two narrow ones; the first and last centers lie at the edges.
    let band = SearchBand(
        lower: [0, 100, 100] + [Int](repeating: 100, count: 10) + [1000, 1000],
        upper: [105, 105, 105] + [Int](repeating: 1005, count: 10) + [1005, 1005], sourceFrames: 1006)
    let limited = band.limited(
        to: 2500, around: [0, 100, 105] + (0..<10).map { 100 + $0 * 100 } + [1000, 1005], sourceFrames: 1006)
    #expect(limited.cellCount <= 2500 && limited.cellCount > 2400)
    for row in [0, 1, 2, 13, 14] {
        #expect(limited.lower[row] == band.lower[row] && limited.upper[row] == band.upper[row])
    }
    // A window at an edge moves inside instead of losing its half.
    let widths = (3...12).map { limited.upper[$0] - limited.lower[$0] }
    #expect(Set(widths).count == 1)
}

@Test func theLineRunsThroughTheAnchorsAndNeverBack() {
    let line = lineThrough(
        [HeardAnchor(row: 4, start: 1, end: 1.2), HeardAnchor(row: 6, start: 0.5, end: 0.7)], rows: 11,
        sourceFrames: 200)
    #expect(line == [0, 27, 55, 82, 110, 110, 110, 132, 154, 176, 199])
}

@Test func wordsOfAnotherTextAreNotBelieved() throws {
    let text = words("one two three four five six seven eight nine ten eleven twelve")
    let marks = text.map { WordMark(range: $0.range, time: Double($0.range.location) / 10) }
    func trusted(_ heardText: String) throws -> Int? {
        try PreparedAlignment.trustedAnchors(
            text, wordMarks: marks, heardWords: heard(heardText), options: AlignmentOptions(), progress: { _ in }
        ).anchors?.count
    }
    #expect(try trusted("one two three four") == 4)
    #expect(try trusted("one two three and then something else") == nil)
    #expect(try trusted("") == nil)
}
