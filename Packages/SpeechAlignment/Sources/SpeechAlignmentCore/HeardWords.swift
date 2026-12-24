import Foundation

/// A word some recognizer heard in the recording, or a few it could not tell apart, in seconds from the start of the
/// file. The times may be coarse: they only show where to look for the word.
public struct HeardWord: Equatable, Sendable {
    public let text: String
    public let start: Double
    public let end: Double
    public init(text: String, start: Double, end: Double) {
        self.text = text
        self.start = start
        self.end = end
    }
}

/// The source frames DTW may visit in every row of the reference.
struct SearchBand: Equatable {
    private(set) var lower: [Int]
    private(set) var upper: [Int]

    /// Limits that never go back and lie inside the source. Neighbouring rows are made to touch, and the band to start
    /// at the first frame and to end at the last, as a path has to.
    init(lower: [Int], upper: [Int], sourceFrames: Int) {
        precondition(lower.count == upper.count && !lower.isEmpty && sourceFrames > 0)
        self.lower = lower
        self.upper = upper
        let last = lower.count - 1
        self.lower[0] = 0
        self.upper[last] = sourceFrames - 1
        for row in stride(from: last, to: 0, by: -1) {
            self.lower[row] = min(self.lower[row], self.upper[row - 1] + 1)
            self.lower[row - 1] = min(self.lower[row - 1], self.lower[row])
        }
    }

    /// `radius` frames on both sides of the centers, or of a straight line.
    init(rows: Int, sourceFrames: Int, radius: Int, centers: [Int]?) {
        let middle = (0..<rows).map { row in
            let raw = centers?[row] ?? (rows > 1 ? Int(Double(row) * Double(sourceFrames - 1) / Double(rows - 1)) : 0)
            return min(sourceFrames - 1, max(0, raw))
        }
        lower = middle.map { max(0, $0 - radius) }
        upper = middle.map { min(sourceFrames - 1, $0 + radius) }
    }

    var cellCount: Int { zip(lower, upper).reduce(0) { $0 + $1.1 - $1.0 + 1 } }
    var widest: Int { zip(lower, upper).reduce(0) { max($0, $1.1 - $1.0 + 1) } }

    /// The same limits for features with a hop `factor` times longer.
    func coarser(by factor: Int, rows: Int, sourceFrames: Int) -> SearchBand {
        let starts = (0..<rows).map { min(lower.count - 1, $0 * factor) }
        let ends = (0..<rows).map { min(upper.count - 1, $0 * factor + factor - 1) }
        return SearchBand(
            lower: starts.map { min(sourceFrames - 1, lower[$0] / factor) },
            upper: ends.map { min(sourceFrames - 1, (upper[$0] + factor - 1) / factor) }, sourceFrames: sourceFrames)
    }

    /// At most about `cells` cells: only the widest rows give way, all to the same width, and keep what is nearest to
    /// the centers.
    func limited(to cells: Int, around centers: [Int], sourceFrames: Int) -> SearchBand {
        guard cellCount > cells else { return self }
        let widths = zip(lower, upper).map { $1 - $0 + 1 }
        var fits = 1
        var tooWide = widest
        while tooWide - fits > 1 {
            let radius = (fits + tooWide) / 2
            if widths.reduce(0, { $0 + min($1, 2 * radius + 1) }) <= cells { fits = radius } else { tooWide = radius }
        }
        let starts = widths.indices.map { row in
            widths[row] <= 2 * fits + 1
                ? lower[row] : min(upper[row] - 2 * fits, max(lower[row], centers[row] - fits))
        }
        return SearchBand(
            lower: starts, upper: widths.indices.map { min(upper[$0], starts[$0] + 2 * fits) },
            sourceFrames: sourceFrames)
    }

    /// Only the part within `radius` of the centers.
    func narrowed(to centers: [Int], radius: Int, sourceFrames: Int) -> SearchBand {
        func inside(_ frame: Int, _ row: Int) -> Int { min(upper[row], max(lower[row], frame)) }
        return SearchBand(
            lower: lower.indices.map { inside(centers[$0] - radius, $0) },
            upper: lower.indices.map { inside(centers[$0] + radius, $0) }, sourceFrames: sourceFrames)
    }
}

/// A word of the text that was heard: the row of the reference where it starts, and the time to look for it, in
/// seconds of the source.
struct HeardAnchor: Equatable {
    let row: Int
    let start: Double
    let end: Double
}

/// The words of the text the recognizer heard, and the share of the text they are.
func heardAnchors(
    _ text: [Word], rows: [Int?], heard: [HeardWord], skipSeconds: Double, ignoring ranges: [AlignmentTimeRange]
) throws -> (anchors: [HeardAnchor], share: Double) {
    var spoken: [(key: String, start: Double?, end: Double?)] = []
    for (index, item) in heard.enumerated() {
        if index & 255 == 0 { try Task.checkCancellation() }
        let start = item.start - skipSeconds
        let end = item.end - skipSeconds
        guard start.isFinite, end.isFinite, start >= 0, end >= start,
            !ranges.contains(where: { $0.start < end && start < $0.end })
        else { continue }
        let parts = words(item.text)
        for (place, part) in parts.enumerated() {
            // Of a few words only the outer times are known.
            spoken.append(
                (matchKey(part.text), place == 0 ? start : nil, place == parts.count - 1 ? end : nil))
        }
    }
    let pairs = try matchingRuns(text.map { matchKey($0.text) }, spoken.map(\.key), minimum: 3)
    let anchors = pairs.compactMap { pair -> HeardAnchor? in
        guard let row = rows[pair.0], let start = spoken[pair.1].start, let end = spoken[pair.1].end else { return nil }
        return HeardAnchor(row: row, start: start, end: end)
    }
    return (anchors, Double(pairs.count) / Double(max(1, text.count)))
}

/// Every heard word starts between `early` seconds before it was heard and the end of what was heard. A path never
/// goes back, so an anchor limits all rows before and after it too.
func corridor(_ anchors: [HeardAnchor], rows: Int, sourceFrames: Int, early: Double = 0.2) -> SearchBand {
    let last = sourceFrames - 1
    var lower = [Int](repeating: 0, count: rows)
    var upper = [Int](repeating: last, count: rows)
    var previous = -1
    for anchor in anchors where anchor.row > previous && anchor.row < rows {
        lower[anchor.row] = min(last, max(0, Int((anchor.start - early) * 100)))
        upper[anchor.row] = min(last, max(0, Int(anchor.end * 100)))
        previous = anchor.row
    }
    for row in 1..<max(1, rows) { lower[row] = max(lower[row], lower[row - 1]) }
    for row in stride(from: rows - 2, through: 0, by: -1) { upper[row] = min(upper[row], upper[row + 1]) }
    var highest = 0
    for row in 0..<rows {
        highest = max(highest, upper[row], lower[row])
        upper[row] = highest
    }
    return SearchBand(lower: lower, upper: upper, sourceFrames: sourceFrames)
}

/// The source frame of every row on straight lines between the anchors, and to both ends of the sound.
func lineThrough(_ anchors: [HeardAnchor], rows: Int, sourceFrames: Int) -> [Int] {
    var points = [(row: 0, frame: 0)]
    for anchor in anchors where anchor.row > points[points.count - 1].row && anchor.row < rows - 1 {
        let frame = min(sourceFrames - 1, max(0, Int((anchor.start + anchor.end) * 50)))
        points.append((anchor.row, max(points[points.count - 1].frame, frame)))
    }
    points.append((max(1, rows - 1), sourceFrames - 1))
    var line: [Int] = []
    for (from, to) in zip(points, points.dropFirst()) {
        for row in from.row..<to.row {
            line.append(from.frame + (to.frame - from.frame) * (row - from.row) / (to.row - from.row))
        }
    }
    line.append(sourceFrames - 1)
    return line
}

private func matchKey(_ word: String) -> String {
    word.lowercased().replacingOccurrences(of: "’", with: "'")
}

/// Pairs of equal words in runs of at least `minimum`, in order in both lists: the longest run first, then the same on
/// either side of it. One or two equal words in a row are often a coincidence.
func matchingRuns(_ a: [String], _ b: [String], minimum: Int) throws -> [(Int, Int)] {
    var places: [String: [Int]] = [:]
    for (index, word) in b.enumerated() { places[word, default: []].append(index) }
    let candidates = a.map { places[$0] ?? [] }
    var pairs: [(Int, Int)] = []
    var rest = [(a.startIndex..<a.endIndex, b.startIndex..<b.endIndex)]
    // Length of the run that ends at a word of `b`, for the last word of `a` and the one before it.
    var lengths = [Int](repeating: 0, count: b.count + 1)
    while let (inA, inB) = rest.popLast() {
        guard inA.count >= minimum, inB.count >= minimum else { continue }
        try Task.checkCancellation()
        var best = (length: 0, a: 0, b: 0)
        var touched: [Int] = []
        for i in inA {
            var current: [(Int, Int)] = []
            let list = candidates[i]
            var low = 0
            var high = list.count
            while low < high {
                let middle = (low + high) / 2
                if list[middle] < inB.lowerBound { low = middle + 1 } else { high = middle }
            }
            while low < list.count, list[low] < inB.upperBound {
                let j = list[low]
                let length = lengths[j] + 1
                current.append((j + 1, length))
                if length > best.length { best = (length, i - length + 1, j - length + 1) }
                low += 1
            }
            for place in touched { lengths[place] = 0 }
            for (place, length) in current { lengths[place] = length }
            touched = current.map(\.0)
        }
        for place in touched { lengths[place] = 0 }
        guard best.length >= minimum else { continue }
        for offset in 0..<best.length { pairs.append((best.a + offset, best.b + offset)) }
        rest.append((inA.lowerBound..<best.a, inB.lowerBound..<best.b))
        rest.append((best.a + best.length..<inA.upperBound, best.b + best.length..<inB.upperBound))
    }
    return pairs.sorted { $0.0 < $1.0 }
}
