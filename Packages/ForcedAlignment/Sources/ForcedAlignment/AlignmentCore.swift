import AVFoundation
import Foundation

struct Word {
    let text: String
    let range: NSRange
}
struct FeatureMatrix {
    let coefficients: [Float]
    let frameCount: Int
    let dimension: Int
    subscript(_ frame: Int, _ coefficient: Int) -> Float { coefficients[frame * dimension + coefficient] }
}
struct DTWCheckpoint {
    let row: Int
    let lower: Int
    let costs: [Float]
}
struct MFCCParameters {
    let filters: Int
    let lowHz: Double
    let highHz: Double
    let preEmphasis: Float
    static let legacyFine = MFCCParameters(filters: 26, lowHz: 0, highHz: 7600, preEmphasis: 0)
    static let legacyCoarse = MFCCParameters(filters: 40, lowHz: 0, highHz: 7600, preEmphasis: 0)
    static let echogarden = MFCCParameters(filters: 40, lowHz: 133.33, highHz: 6855.5, preEmphasis: 0.97)
}
/// What the algorithm reports while it works.
enum AlignmentEvent: Sendable {
    case diagnostic(String)
    case referenceFeatures
    case sourceFeatures
    case coarsePass
    case finePass
    case forward(row: Int, total: Int)
}

typealias AlignmentEventHandler = @Sendable (AlignmentEvent) -> Void

private let wordPattern = try! NSRegularExpression(
    pattern: #"(?:[\p{L}\p{N}-]+(?:\.[\p{L}\p{N}-]+)+)|[\p{L}\p{N}]+(?:['’][\p{L}\p{N}]+)*"#)

func words(_ text: String) -> [Word] {
    let ns = text as NSString
    return wordPattern.matches(in: text, range: NSRange(location: 0, length: ns.length)).map {
        Word(text: ns.substring(with: $0.range), range: $0.range)
    }
}

/// Whether the voice could not read the text and spelled it, as an English voice does with Cyrillic, Hebrew, Arabic
/// or Chinese. Such speech aligns to anything, seconds or minutes off. A word read whole has one mark. Numbers and
/// addresses have many in any language, so only words of letters count.
func isSpelledOut(_ words: [Word], wordMarks: [WordMark]) -> Bool {
    let marks = wordMarks.map(\.range.location).sorted()
    var next = 0
    var plain = 0
    var spelled = 0
    for word in words {
        while next < marks.count, marks[next] < word.range.location { next += 1 }
        let first = next
        while next < marks.count, marks[next] < NSMaxRange(word.range) { next += 1 }
        let isPlain =
            word.range.length > 1
            && word.text.unicodeScalars.allSatisfy { $0.properties.isAlphabetic || $0 == "'" || $0 == "’" }
        guard isPlain else { continue }
        plain += 1
        if next - first > 2 { spelled += 1 }
    }
    // Ordinary books have none; a text full of names such as "Nguyễn" reached 11 %.
    return spelled > 2 && Double(spelled) > Double(plain) * 0.15
}

func decodeMono16k(
    _ url: URL, progress: AlignmentEventHandler,
    onChunk: (UnsafeBufferPointer<Float>) throws -> Void
) throws {
    let file = try AVAudioFile(forReading: url)
    let inputFormat = file.processingFormat
    progress(.diagnostic("[audio] decoding \(url.lastPathComponent): \(inputFormat), \(file.length) frames"))
    guard
        let outputFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32, sampleRate: 16000, channels: 1, interleaved: false),
        let converter = AVAudioConverter(from: inputFormat, to: outputFormat)
    else {
        throw NSError(
            domain: "AVSpeechDTW", code: 1,
            userInfo: [NSLocalizedDescriptionKey: "Could not create 16 kHz mono audio converter"])
    }
    converter.downmix = true

    let inputChunkFrames: AVAudioFrameCount = 65536
    guard let inputBuffer = AVAudioPCMBuffer(pcmFormat: inputFormat, frameCapacity: inputChunkFrames) else {
        throw NSError(domain: "AVSpeechDTW", code: 2)
    }
    let outputCapacity = AVAudioFrameCount(
        ceil(Double(inputChunkFrames) * outputFormat.sampleRate / inputFormat.sampleRate) + 4096)
    guard let outputBuffer = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: outputCapacity),
        let outputSamples = outputBuffer.floatChannelData?[0]
    else {
        throw NSError(domain: "AVSpeechDTW", code: 3)
    }

    var reachedEnd = false
    var readError: Error?
    var framesRead: Int64 = 0
    while true {
        try Task.checkCancellation()
        outputBuffer.frameLength = 0
        var conversionError: NSError?
        let status = converter.convert(to: outputBuffer, error: &conversionError) { _, inputStatus in
            if reachedEnd {
                inputStatus.pointee = .endOfStream
                return nil
            }
            let remaining = file.length - file.framePosition
            guard remaining > 0 else {
                reachedEnd = true
                inputStatus.pointee = .endOfStream
                return nil
            }
            do {
                let count = AVAudioFrameCount(min(Int64(inputChunkFrames), remaining))
                try file.read(into: inputBuffer, frameCount: count)
                framesRead += Int64(inputBuffer.frameLength)
                if inputBuffer.frameLength == 0 {
                    reachedEnd = true
                    inputStatus.pointee = .endOfStream
                    return nil
                }
                inputStatus.pointee = .haveData
                return inputBuffer
            } catch {
                readError = error
                reachedEnd = true
                inputStatus.pointee = .endOfStream
                return nil
            }
        }
        if let readError {
            progress(
                .diagnostic(
                    "[audio] decoder read failed after \(framesRead) source frames: \(readError.localizedDescription)"))
            throw readError
        }
        if let conversionError {
            progress(
                .diagnostic(
                    "[audio] converter failed after \(framesRead) source frames: \(conversionError.localizedDescription)"
                ))
            throw conversionError
        }
        if outputBuffer.frameLength > 0 {
            try onChunk(UnsafeBufferPointer(start: outputSamples, count: Int(outputBuffer.frameLength)))
        }
        switch status {
        case .haveData, .inputRanDry:
            continue
        case .endOfStream:
            return
        case .error:
            throw NSError(
                domain: "AVSpeechDTW", code: 4, userInfo: [NSLocalizedDescriptionKey: "Audio conversion failed"])
        @unknown default:
            throw NSError(
                domain: "AVSpeechDTW", code: 5, userInfo: [NSLocalizedDescriptionKey: "Unknown audio conversion status"]
            )
        }
    }
}

func resample(_ x: [Float], from rate: Double) -> [Float] {
    guard abs(rate - 16000) > 1 else { return x }
    let count = Int(Double(x.count) * 16000 / rate)
    return (0..<count).map { i in
        let p = Double(i) * rate / 16000
        let a = min(Int(p), x.count - 1)
        let b = min(a + 1, x.count - 1)
        return x[a] * Float(1 - (p - Double(a))) + x[b] * Float(p - Double(a))
    }
}

func fft(_ realIn: [Float]) -> [Float] {
    let n = realIn.count
    var re = realIn
    var im = [Float](repeating: 0, count: n)
    var j = 0
    for i in 1..<n {
        var bit = n >> 1
        while j & bit != 0 {
            j ^= bit
            bit >>= 1
        }
        j ^= bit
        if i < j {
            re.swapAt(i, j)
            im.swapAt(i, j)
        }
    }
    var len = 2
    while len <= n {
        let angle = -2 * Double.pi / Double(len)
        let wr0 = Float(cos(angle))
        let wi0 = Float(sin(angle))
        for base in stride(from: 0, to: n, by: len) {
            var wr: Float = 1
            var wi: Float = 0
            for k in 0..<(len / 2) {
                let u = base + k
                let v = u + len / 2
                let tr = wr * re[v] - wi * im[v]
                let ti = wr * im[v] + wi * re[v]
                re[v] = re[u] - tr
                im[v] = im[u] - ti
                re[u] += tr
                im[u] += ti
                let nw = wr * wr0 - wi * wi0
                wi = wr * wi0 + wi * wr0
                wr = nw
            }
        }
        len <<= 1
    }
    return (0...(n / 2)).map { i in re[i] * re[i] + im[i] * im[i] }
}

func hzMel(_ hz: Double) -> Double { 2595 * log10(1 + hz / 700) }
func melHz(_ mel: Double) -> Double { 700 * (pow(10, mel / 2595) - 1) }

final class StreamingFeatureExtractor {
    private let hop: Int, win: Int, size: Int, filters: Int, bins: Int, frameCountEstimate: Int
    private let preEmphasis: Float
    private let progress: AlignmentEventHandler
    private let points: [Int]
    private var pending = [Float](), pendingBase = 0, totalSamples = 0, nextFrameStart = 0
    private var previousSample: Float?
    private(set) var result = [Float]()

    init(
        hop: Int, win: Int, size: Int, parameters: MFCCParameters, frameCountEstimate: Int,
        progress: @escaping AlignmentEventHandler
    ) {
        self.hop = hop
        self.win = win
        self.size = size
        self.filters = parameters.filters
        self.preEmphasis = parameters.preEmphasis
        self.progress = progress
        let binCount = size / 2 + 1
        self.bins = binCount
        self.frameCountEstimate = max(1, frameCountEstimate)
        let lo = hzMel(parameters.lowHz)
        let hi = hzMel(parameters.highHz)
        self.points = (0...(parameters.filters + 1)).map {
            melHz(lo + (hi - lo) * Double($0) / Double(parameters.filters + 1))
        }
        .map { min(binCount - 1, max(0, Int(Double(size) * $0 / 16000))) }
        result.reserveCapacity(frameCountEstimate * 13)
    }

    func append(_ samples: UnsafeBufferPointer<Float>) throws {
        if preEmphasis == 0 {
            pending.append(contentsOf: samples)
            totalSamples += samples.count
        } else {
            for sample in samples {
                pending.append(previousSample.map { sample - preEmphasis * $0 } ?? sample)
                previousSample = sample
                totalSamples += 1
            }
        }
        try process(final: false)
    }

    func finish() throws -> FeatureMatrix {
        try process(final: true)
        return FeatureMatrix(coefficients: result, frameCount: result.count / 13, dimension: 13)
    }

    private func process(final: Bool) throws {
        if final && totalSamples == 0 && result.isEmpty { try appendFrame(start: 0) }
        while nextFrameStart < totalSamples && (final || nextFrameStart + win <= totalSamples) {
            try Task.checkCancellation()
            try appendFrame(start: nextFrameStart)
            nextFrameStart += hop
        }
        let discard = min(pending.count, max(0, nextFrameStart - pendingBase))
        if discard > 0 {
            pending.removeFirst(discard)
            pendingBase += discard
        }
    }

    private func appendFrame(start: Int) throws {
        var frame = [Float](repeating: 0, count: size)
        for i in 0..<win {
            let absolute = start + i
            if absolute < totalSamples {
                let phase = 2.0 * Double.pi * Double(i) / Double(win - 1)
                frame[i] = pending[absolute - pendingBase] * Float(0.54 - 0.46 * cos(phase))
            }
        }
        let power = fft(frame)
        var mel = [Double](repeating: 0, count: filters)
        for m in 0..<filters {
            let a = points[m]
            let b = max(points[m] + 1, points[m + 1])
            let c = max(points[m + 1] + 1, points[m + 2])
            if a < b { for k in a..<min(b, bins) { mel[m] += Double(power[k]) * Double(k - a) / Double(b - a) } }
            if b < c { for k in b..<min(c, bins) { mel[m] += Double(power[k]) * Double(c - k) / Double(c - b) } }
            mel[m] = log(max(mel[m], 1e-10))
        }
        var coefficients = [Float](repeating: 0, count: 13)
        for c in 0..<13 {
            var sum = 0.0
            for m in 0..<filters { sum += mel[m] * cos(Double.pi * Double(c) * (Double(m) + 0.5) / Double(filters)) }
            coefficients[c] = Float(sum)
        }
        result.append(contentsOf: coefficients)
        let index = result.count / 13
        if index > 0 && index % 5000 == 0 {
            progress(.diagnostic("[mfcc] \(index)/\(frameCountEstimate) frames (\(index*100/frameCountEstimate)%)"))
        }
    }
}

final class StreamingRMSExtractor {
    private var pending = [Float]()
    private(set) var values = [Float]()

    func append(_ samples: UnsafeBufferPointer<Float>) {
        pending.append(contentsOf: samples)
        let completeFrames = pending.count / 160
        guard completeFrames > 0 else { return }
        for frame in 0..<completeFrames {
            let start = frame * 160
            var energy: Float = 0
            for i in start..<(start + 160) { energy += pending[i] * pending[i] }
            values.append(sqrt(energy / 160))
        }
        pending.removeFirst(completeFrames * 160)
    }

    func finish() -> [Float] {
        if !pending.isEmpty {
            var energy: Float = 0
            for sample in pending { energy += sample * sample }
            values.append(sqrt(energy / Float(pending.count)))
            pending.removeAll(keepingCapacity: false)
        }
        return values
    }
}

struct AudioFeatures {
    let coarse: FeatureMatrix?
    let fine: FeatureMatrix
    let rms: [Float]?
}

func extractAudioFeatures(
    _ url: URL, includeCoarse: Bool, includeRMS: Bool, profile: String,
    ignoreRanges: [Range<Double>] = [], progress: @escaping AlignmentEventHandler
) throws -> AudioFeatures {
    let file = try AVAudioFile(forReading: url)
    for range in ignoreRanges
    where !range.lowerBound.isFinite || range.lowerBound < 0 || range.isEmpty {
        throw AlignmentError.invalidInput("The ignored times must start at 0 or later and have a duration.")
    }
    let estimatedSamples = Int(Double(file.length) * 16000 / file.processingFormat.sampleRate)
    let fineParameters = profile == "echogarden" ? MFCCParameters.echogarden : MFCCParameters.legacyFine
    let coarseParameters = profile == "echogarden" ? MFCCParameters.echogarden : MFCCParameters.legacyCoarse
    let fine = StreamingFeatureExtractor(
        hop: 160, win: 400, size: 512, parameters: fineParameters, frameCountEstimate: (estimatedSamples + 159) / 160,
        progress: progress)
    let coarse =
        includeCoarse
        ? StreamingFeatureExtractor(
            hop: 1280, win: 2560, size: 4096, parameters: coarseParameters,
            frameCountEstimate: (estimatedSamples + 1279) / 1280, progress: progress) : nil
    let rms = includeRMS ? StreamingRMSExtractor() : nil
    var sampleOffset = 0
    try decodeMono16k(url, progress: progress) { chunk in
        try Task.checkCancellation()
        if ignoreRanges.isEmpty {
            try fine.append(chunk)
            try coarse?.append(chunk)
            rms?.append(chunk)
        } else {
            var masked = Array(chunk)
            let chunkStart = sampleOffset
            let chunkEnd = chunkStart + masked.count
            // The end of a range may lie far past the end of the file, or have none.
            func sample(_ seconds: Double, _ rule: FloatingPointRoundingRule) -> Int {
                Int(min(seconds * 16000, Double(chunkEnd)).rounded(rule))
            }
            for range in ignoreRanges {
                let lower = max(chunkStart, sample(range.lowerBound, .down))
                let upper = min(chunkEnd, sample(range.upperBound, .up))
                if lower < upper {
                    for index in (lower - chunkStart)..<(upper - chunkStart) { masked[index] = 0 }
                }
            }
            try masked.withUnsafeBufferPointer { buffer in
                try fine.append(buffer)
                try coarse?.append(buffer)
                rms?.append(buffer)
            }
        }
        sampleOffset += chunk.count
    }
    return AudioFeatures(coarse: try coarse?.finish(), fine: try fine.finish(), rms: rms?.finish())
}

func distance(_ a: FeatureMatrix, _ ai: Int, _ b: FeatureMatrix, _ bi: Int) -> Float {
    var s: Float = 0
    for i in 1..<a.dimension {
        let d = a[ai, i] - b[bi, i]
        s += d * d
    }
    return sqrt(s)
}

func lastActiveFrame(_ rms: [Float], from startFrame: Int, through endFrame: Int, thresholdDB: Float = -40) -> Int? {
    let threshold = pow(10, thresholdDB / 20)
    let lo = max(0, startFrame)
    let hi = min(endFrame, rms.count)
    guard hi > lo else { return nil }
    for frame in stride(from: hi - 1, through: lo, by: -1) {
        if rms[frame] >= threshold { return frame + 1 }
    }
    return nil
}

func dtwFull(
    _ ref: FeatureMatrix, _ src: FeatureMatrix, radius: Int, centers: [Int]? = nil,
    midpointPath: Bool = false, progress: @escaping AlignmentEventHandler
) throws -> [Int] {
    let n = ref.frameCount
    let m = src.frameCount
    let inf = Float.greatestFiniteMagnitude / 4
    let width = 2 * radius + 1
    var back = [UInt8](repeating: 0, count: (n * width + 3) / 4)
    var prev = [Float](repeating: inf, count: m)
    var cur = [Float](repeating: inf, count: m)
    for i in 0..<n {
        if i & 255 == 0 { try Task.checkCancellation() }
        let rawCenter = centers?[i] ?? (n > 1 ? Int(Double(i) * Double(m - 1) / Double(n - 1)) : 0)
        let center = min(m - 1, max(0, rawCenter))
        let l = max(0, center - radius)
        let r = min(m - 1, center + radius)
        if l > r { throw AlignmentError.invalidInput("DTW row \(i) has an empty search band") }
        if l > 0 { cur[l - 1] = inf }
        for j in l...r { cur[j] = inf }
        for j in l...r {
            let cost = distance(ref, i, src, j)
            if i == 0 && j == 0 {
                cur[j] = cost
                continue
            }
            var best = inf
            var move: UInt8 = 255
            if i > 0 && j > 0 && prev[j - 1] < best {
                best = prev[j - 1]
                move = 0
            }
            if i > 0 && prev[j] < best {
                best = prev[j]
                move = 1
            }
            if j > 0 && cur[j - 1] < best {
                best = cur[j - 1]
                move = 2
            }
            if best < inf {
                cur[j] = best + cost
                let cell = i * width + (j - l)
                let shift = (cell & 3) * 2
                back[cell >> 2] = (back[cell >> 2] & ~(UInt8(3) << shift)) | (move << shift)
            }
        }
        swap(&prev, &cur)
        if i % 500 == 0 { progress(.forward(row: i, total: n)) }
    }
    if prev[m - 1] >= inf {
        throw AlignmentError.invalidInput(
            "DTW path cannot reach the final audio frame; increase window or inspect coarse path")
    }
    var i = n - 1
    var j = m - 1
    var path = [Int](repeating: 0, count: n)
    var pathMin = [Int](repeating: m, count: n)
    var pathMax = [Int](repeating: -1, count: n)
    var edgeSteps = 0
    var audioBoundarySteps = 0
    var maxLinearDeviation = 0.0
    while i >= 0 && j >= 0 {
        if i & 255 == 0 { try Task.checkCancellation() }
        pathMin[i] = min(pathMin[i], j)
        pathMax[i] = max(pathMax[i], j)
        if i == 0 && j == 0 { break }
        let rawCenter = centers?[i] ?? (n > 1 ? Int(Double(i) * Double(m - 1) / Double(n - 1)) : 0)
        let center = min(m - 1, max(0, rawCenter))
        let l = max(0, center - radius)
        let idx = i * width + (j - l)
        guard idx >= 0 && idx < n * width && j >= l && j <= min(m - 1, center + radius) else {
            throw AlignmentError.invalidInput("DTW backtrace left its search band at row \(i)")
        }
        let upper = min(m - 1, center + radius)
        if (center - radius > 0 && j - l <= 1) || (center + radius < m - 1 && upper - j <= 1) { edgeSteps += 1 }
        if (center - radius <= 0 && j <= 1) || (center + radius >= m - 1 && m - 1 - j <= 1) { audioBoundarySteps += 1 }
        let linear = n > 1 ? Double(i) * Double(m - 1) / Double(n - 1) : 0
        maxLinearDeviation = max(maxLinearDeviation, abs(Double(j) - linear))
        let move = (back[idx >> 2] >> ((idx & 3) * 2)) & 3
        switch move {
        case 0:
            i -= 1
            j -= 1
        case 1: i -= 1
        case 2: j -= 1
        default: throw AlignmentError.invalidInput("DTW backtrace encountered an unset pointer at row \(i)")
        }
    }
    for k in 0..<n {
        if pathMax[k] >= 0 {
            path[k] = midpointPath ? (pathMin[k] + pathMax[k]) / 2 : pathMin[k]
        }
    }
    if i > 0 { for k in 0..<i { path[k] = path[i] } }
    progress(
        .diagnostic(
            "[dtw] max linear deviation: \(Int(maxLinearDeviation)) frames; artificial-window edge steps: \(edgeSteps); audio-boundary steps: \(audioBoundarySteps)"
        ))
    return path
}

/// Keeps the moves of one block at a time, at 2 bits a cell: a block ends after `blockRows` rows, or before it has more
/// than `blockCells` cells, since a few rows may be as wide as an hour of sound.
func dtwCheckpointed(
    _ ref: FeatureMatrix, _ src: FeatureMatrix, band limits: SearchBand,
    blockRows: Int, blockCells: Int = 64 << 20, midpointPath: Bool = false,
    progress: @escaping AlignmentEventHandler
) throws -> [Int] {
    let n = ref.frameCount
    let m = src.frameCount
    let inf = Float.greatestFiniteMagnitude / 4
    guard n > 0 && m > 0 else { throw AlignmentError.invalidInput("DTW requires non-empty feature matrices") }
    let block = max(1, blockRows)
    func band(_ row: Int) -> (lower: Int, upper: Int) { (limits.lower[row], limits.upper[row]) }

    var checkpoints = [DTWCheckpoint]()
    var cellsInBlock = 0
    var largestBlock = 0
    var prev = [Float](repeating: inf, count: m)
    var cur = [Float](repeating: inf, count: m)
    var prevBand: (Int, Int)?
    var curBand: (Int, Int)?
    for row in 0..<n {
        if row & 255 == 0 { try Task.checkCancellation() }
        let b = band(row)
        if let stale = curBand {
            if stale.0 < b.lower { for k in stale.0..<min(stale.1 + 1, b.lower) { cur[k] = inf } }
            if stale.1 > b.upper { for k in max(stale.0, b.upper + 1)...stale.1 { cur[k] = inf } }
        }
        if b.lower > 0 { cur[b.lower - 1] = inf }
        for j in b.lower...b.upper {
            cur[j] = inf
            let cost = distance(ref, row, src, j)
            if row == 0 && j == 0 {
                cur[j] = cost
                continue
            }
            var best = inf
            if row > 0 && j > 0 && prev[j - 1] < best { best = prev[j - 1] }
            if row > 0 && prev[j] < best { best = prev[j] }
            if j > 0 && cur[j - 1] < best { best = cur[j - 1] }
            if best < inf { cur[j] = best + cost }
        }
        // The moves of a checkpoint's own row belong to the block before it.
        cellsInBlock += b.upper - b.lower + 1
        largestBlock = max(largestBlock, cellsInBlock)
        let nextCells = row + 1 < n ? band(row + 1).upper - band(row + 1).lower + 1 : 0
        if row == 0 || row - checkpoints[checkpoints.count - 1].row >= block || cellsInBlock + nextCells > blockCells {
            cellsInBlock = 0
            checkpoints.append(DTWCheckpoint(row: row, lower: b.lower, costs: Array(cur[b.lower...b.upper])))
        }
        swap(&prev, &cur)
        curBand = prevBand
        prevBand = (b.lower, b.upper)
        if row % 500 == 0 { progress(.forward(row: row, total: n)) }
    }
    guard prev[m - 1] < inf else {
        throw AlignmentError.invalidInput(
            "DTW path cannot reach the final audio frame; increase window or inspect coarse path")
    }
    let checkpointBytes = checkpoints.reduce(0) { $0 + $1.costs.count * MemoryLayout<Float>.stride }
    let checkpointMiB = Double(checkpointBytes) / Double(1024 * 1024)
    let pointerMiB = Double(largestBlock) / 4 / 1024 / 1024
    progress(
        .diagnostic(
            String(
                format: "[dtw] checkpoints: %d, cost rows ~%.2f MiB; block backpointers ≤%.2f MiB", checkpoints.count,
                checkpointMiB, pointerMiB)))

    var path = [Int](repeating: 0, count: n)
    var pathMin = [Int](repeating: m, count: n)
    var pathMax = [Int](repeating: -1, count: n)
    var edgeSteps = 0
    var audioBoundarySteps = 0
    var maxLinearDeviation = 0.0
    var endRow = n - 1
    var j = m - 1
    while endRow > 0 {
        guard let checkpoint = checkpoints.popLast() else {
            throw AlignmentError.invalidInput("Missing DTW checkpoint before row \(endRow)")
        }
        let startRow = checkpoint.row
        guard startRow < endRow else { continue }
        var blockPrev = [Float](repeating: inf, count: m)
        var blockCur = [Float](repeating: inf, count: m)
        for offset in checkpoint.costs.indices { blockPrev[checkpoint.lower + offset] = checkpoint.costs[offset] }
        var blockPrevBand: (Int, Int)? = (band(startRow).lower, band(startRow).upper)
        var blockCurBand: (Int, Int)?
        // Where the cells of every row begin.
        var firstCells = [0]
        for row in (startRow + 1)...endRow {
            firstCells.append(firstCells[firstCells.count - 1] + band(row).upper - band(row).lower + 1)
        }
        var back = [UInt8](repeating: 0, count: (firstCells[firstCells.count - 1] + 3) / 4)
        for row in (startRow + 1)...endRow {
            if row & 255 == 0 { try Task.checkCancellation() }
            let b = band(row)
            if let stale = blockCurBand {
                if stale.0 < b.lower { for k in stale.0..<min(stale.1 + 1, b.lower) { blockCur[k] = inf } }
                if stale.1 > b.upper { for k in max(stale.0, b.upper + 1)...stale.1 { blockCur[k] = inf } }
            }
            if b.lower > 0 { blockCur[b.lower - 1] = inf }
            let firstCell = firstCells[row - startRow - 1]
            for k in b.lower...b.upper {
                blockCur[k] = inf
                let cost = distance(ref, row, src, k)
                var best = inf
                var move: UInt8 = 255
                if k > 0 && blockPrev[k - 1] < best {
                    best = blockPrev[k - 1]
                    move = 0
                }
                if blockPrev[k] < best {
                    best = blockPrev[k]
                    move = 1
                }
                if k > 0 && blockCur[k - 1] < best {
                    best = blockCur[k - 1]
                    move = 2
                }
                if best < inf {
                    blockCur[k] = best + cost
                    let cell = firstCell + (k - b.lower)
                    let shift = (cell & 3) * 2
                    back[cell >> 2] = (back[cell >> 2] & ~(UInt8(3) << shift)) | (move << shift)
                }
            }
            swap(&blockPrev, &blockCur)
            blockCurBand = blockPrevBand
            blockPrevBand = (b.lower, b.upper)
        }
        var row = endRow
        while row > startRow {
            if row & 255 == 0 { try Task.checkCancellation() }
            pathMin[row] = min(pathMin[row], j)
            pathMax[row] = max(pathMax[row], j)
            let b = band(row)
            guard j >= b.lower && j <= b.upper else {
                throw AlignmentError.invalidInput("DTW checkpoint backtrace left its search band at row \(row)")
            }
            let cell = firstCells[row - startRow - 1] + (j - b.lower)
            if (b.lower > 0 && j - b.lower <= 1) || (b.upper < m - 1 && b.upper - j <= 1) {
                edgeSteps += 1
            }
            if (b.lower == 0 && j <= 1) || (b.upper == m - 1 && m - 1 - j <= 1) {
                audioBoundarySteps += 1
            }
            maxLinearDeviation = max(
                maxLinearDeviation, abs(Double(j) - (n > 1 ? Double(row) * Double(m - 1) / Double(n - 1) : 0)))
            let move = (back[cell >> 2] >> ((cell & 3) * 2)) & 3
            switch move {
            case 0:
                row -= 1
                j -= 1
            case 1: row -= 1
            case 2: j -= 1
            default: throw AlignmentError.invalidInput("DTW checkpoint backtrace hit an unset pointer at row \(row)")
            }
        }
        pathMin[startRow] = min(pathMin[startRow], j)
        pathMax[startRow] = max(pathMax[startRow], j)
        endRow = startRow
    }
    while j >= 0 {
        pathMin[0] = min(pathMin[0], j)
        pathMax[0] = max(pathMax[0], j)
        if j == 0 { break }
        j -= 1
    }
    for row in 0..<n where pathMax[row] >= 0 {
        path[row] = midpointPath ? (pathMin[row] + pathMax[row]) / 2 : pathMin[row]
    }
    progress(
        .diagnostic(
            "[dtw] max linear deviation: \(Int(maxLinearDeviation)) frames; artificial-window edge steps: \(edgeSteps); audio-boundary steps: \(audioBoundarySteps)"
        ))
    return path
}

func alignDTW(
    _ ref: FeatureMatrix, _ src: FeatureMatrix, radius: Int, centers: [Int]? = nil,
    blockRows: Int, midpointPath: Bool = false, memoryMode: String,
    progress: @escaping AlignmentEventHandler
) throws -> [Int] {
    if memoryMode == "full" {
        return try dtwFull(ref, src, radius: radius, centers: centers, midpointPath: midpointPath, progress: progress)
    }
    guard ref.frameCount > 0, src.frameCount > 0 else {
        throw AlignmentError.invalidInput("DTW requires non-empty feature matrices")
    }
    let band = SearchBand(rows: ref.frameCount, sourceFrames: src.frameCount, radius: radius, centers: centers)
    return try dtwCheckpointed(
        ref, src, band: band, blockRows: blockRows, midpointPath: midpointPath, progress: progress)
}

func interpolatedFineCenters(
    coarsePath: [Int], coarseHopSeconds: Double, fineFrameCount: Int, fineSourceFrameCount: Int, fineHopSeconds: Double
) -> [Int] {
    guard !coarsePath.isEmpty else { return [] }
    return (0..<fineFrameCount).map { frame in
        let coarsePos = Double(frame) * fineHopSeconds / coarseHopSeconds
        let lo = min(coarsePath.count - 1, Int(coarsePos))
        let hi = min(coarsePath.count - 1, lo + 1)
        let fraction = coarsePos - Double(lo)
        let sourceCoarse = Double(coarsePath[lo]) * (1 - fraction) + Double(coarsePath[hi]) * fraction
        return min(fineSourceFrameCount - 1, max(0, Int((sourceCoarse * coarseHopSeconds / fineHopSeconds).rounded())))
    }
}

enum AlignmentMode: String { case single, multipass }
enum AlignmentMemoryMode: String { case full, checkpointed }
enum AlignmentMFCCProfile: String { case legacy, echogarden }

/// Settings of the experiments. The defaults are what the measurements chose.
struct AlignmentOptions: Sendable {
    var mode = AlignmentMode.multipass
    var memoryMode = AlignmentMemoryMode.checkpointed
    var mfccProfile = AlignmentMFCCProfile.legacy
    var coarseRadiusSeconds = 360.0
    var fineRadiusSeconds = 20.0
    var singleRadiusSeconds = 45.0
    var ignoreRanges: [Range<Double>] = []
}

struct AlignmentToken: Equatable, Sendable {
    let word: String
    let range: NSRange
    let startTime: Double
    let endTime: Double
}

struct AlignmentResult: Equatable, Sendable {
    let tokens: [AlignmentToken]
    /// What part of the text the recognizer heard. Nil without heard words.
    var heardShare: Double?
    /// Whether the heard words were trusted.
    var isHeardUsed = false
    let interpolatedWordIndices: [Int]
    let adjustedStartWordIndices: [Int]
    let phonemeEndWordCount: Int
}

/// Marks come from any voice: a wrong one must not stop the app, nor quietly spoil the result.
private func checkMarks(_ marks: [(range: NSRange, time: Double)], of kind: String, in text: String) throws {
    let length = text.utf16.count
    var last = 0.0
    for (range, time) in marks {
        guard time.isFinite, time >= 0 else {
            throw AlignmentError.invalidReference("a \(kind) has the time \(time)")
        }
        guard time >= last else {
            throw AlignmentError.invalidReference("a \(kind) at \(time) s comes after one at \(last) s")
        }
        guard range.location >= 0, range.length >= 0, range.location <= length, range.length <= length - range.location
        else {
            throw AlignmentError.invalidReference(
                "a \(kind) at \(time) s has the range \(range.location), \(range.length) outside the text")
        }
        last = time
    }
}

/// Nil for a file without sound.
private func seconds(of url: URL) throws -> Double? {
    let file = try AVAudioFile(forReading: url)
    return file.length > 0 ? Double(file.length) / file.processingFormat.sampleRate : nil
}

/// An alignment with the sound analyzed: what can be done while a recognizer still listens.
struct PreparedAlignment {
    let text: AlignmentText
    /// The words of the spoken text.
    let wordList: [Word]
    let wordMarks: [WordMark]
    let phonemeMarks: [PhonemeMark]
    let options: AlignmentOptions
    let reference: AudioFeatures
    let source: AudioFeatures
    let recordingSeconds: Double

    /// Refuses a text the voice could not read before it opens the audio.
    init(
        sourceAudioURL: URL, referenceAudioURL: URL, text: AlignmentText,
        wordMarks: [WordMark], phonemeMarks: [PhonemeMark] = [], options: AlignmentOptions = AlignmentOptions(),
        progress: @escaping AlignmentEventHandler = { _ in }
    ) throws {
        let wordList = words(text.spokenText)
        guard !wordList.isEmpty else { throw AlignmentError.noWords }
        try checkMarks(wordMarks.map { ($0.range, $0.time) }, of: "word", in: text.spokenText)
        try checkMarks(phonemeMarks.map { ($0.range, $0.time) }, of: "phoneme", in: text.spokenText)
        guard wordMarks.count >= Int(Double(wordList.count) * 0.8) else {
            throw AlignmentError.unreadText(spoken: wordMarks.count, words: wordList.count)
        }
        guard !isSpelledOut(wordList, wordMarks: wordMarks) else { throw AlignmentError.spelledOutText }
        guard let spokenSeconds = try seconds(of: referenceAudioURL) else {
            throw AlignmentError.invalidReference("its audio is empty")
        }
        // The marks go forward, so the last ones tell. A voice may round them up.
        if let last = [wordMarks.last?.time, phonemeMarks.last?.time].compactMap({ $0 }).max(), last > spokenSeconds + 1
        {
            throw AlignmentError.invalidReference(
                "a mark at \(last) s is past the end of its audio, \(spokenSeconds) s")
        }
        guard let recordingSeconds = try seconds(of: sourceAudioURL) else {
            throw AlignmentError.invalidInput("The recording is empty.")
        }
        self.recordingSeconds = recordingSeconds
        let profile = options.mfccProfile.rawValue
        progress(.diagnostic("[mfcc] profile: \(profile)"))
        progress(.referenceFeatures)
        progress(.diagnostic("[audio] streaming reference through MFCC"))
        reference = try extractAudioFeatures(
            referenceAudioURL, includeCoarse: options.mode == .multipass, includeRMS: false, profile: profile,
            progress: progress)
        progress(.sourceFeatures)
        progress(.diagnostic("[audio] streaming source through MFCC"))
        source = try extractAudioFeatures(
            sourceAudioURL, includeCoarse: options.mode == .multipass, includeRMS: true, profile: profile,
            ignoreRanges: options.ignoreRanges, progress: progress)
        self.text = text
        self.wordList = wordList
        self.wordMarks = wordMarks
        self.phonemeMarks = phonemeMarks
        self.options = options
    }

    /// Below this share of the text the heard words are ignored: they are of another text or another language.
    static let minimumHeardShare = 0.3

    static func trustedAnchors(
        _ text: [Word], wordMarks: [WordMark], heardWords: [HeardWord], seconds: Double = .infinity,
        options: AlignmentOptions, progress: AlignmentEventHandler
    ) throws -> (anchors: [HeardAnchor]?, share: Double?) {
        guard !heardWords.isEmpty else { return (nil, nil) }
        let marks = wordMarks.sorted { $0.range.location < $1.range.location }
        var next = 0
        let rows = text.map { word -> Int? in
            while next < marks.count, marks[next].range.location < word.range.location { next += 1 }
            guard next < marks.count, marks[next].range.location < NSMaxRange(word.range) else { return nil }
            return max(0, Int(marks[next].time * 100))
        }
        let (anchors, share) = try heardAnchors(
            text, rows: rows, heard: heardWords, seconds: seconds, ignoring: options.ignoreRanges)
        progress(.diagnostic("[heard] \(Int(share * 100)) % of the text, \(anchors.count) anchors"))
        return (share >= minimumHeardShare && !anchors.isEmpty ? anchors : nil, share)
    }

    /// `heardWords` is what a recognizer heard in the source, in order. It aligns better and faster than the sound
    /// alone. Without it, or when too little of it is in the text, only the sound is compared.
    func align(
        heardWords: [HeardWord] = [], progress: @escaping AlignmentEventHandler = { _ in }
    ) throws -> AlignmentResult {
        let aligned = try alignSpokenWords(heardWords: heardWords, progress: progress)
        let display = text.text as NSString
        var startTimes = [Double?](repeating: nil, count: text.wordRanges.count)
        var endTimes = [Double?](repeating: nil, count: text.wordRanges.count)
        for (speechIndex, displayIndex) in text.wordOfSpokenWord.enumerated() {
            let token = aligned.tokens[speechIndex]
            startTimes[displayIndex] = min(startTimes[displayIndex] ?? token.startTime, token.startTime)
            endTimes[displayIndex] = max(endTimes[displayIndex] ?? token.endTime, token.endTime)
        }
        let tokens = text.wordRanges.enumerated().compactMap { index, range -> AlignmentToken? in
            guard let start = startTimes[index], let end = endTimes[index] else { return nil }
            return AlignmentToken(word: display.substring(with: range), range: range, startTime: start, endTime: end)
        }
        func mapWordIndices(_ indices: [Int]) -> [Int] {
            Array(
                Set(
                    indices.compactMap {
                        text.wordOfSpokenWord.indices.contains($0)
                            ? text.wordOfSpokenWord[$0] : nil
                    })
            ).sorted()
        }
        return AlignmentResult(
            tokens: tokens, heardShare: aligned.heardShare, isHeardUsed: aligned.isHeardUsed,
            interpolatedWordIndices: mapWordIndices(aligned.interpolatedWordIndices),
            adjustedStartWordIndices: mapWordIndices(aligned.adjustedStartWordIndices),
            phonemeEndWordCount: min(aligned.phonemeEndWordCount, text.wordRanges.count))
    }

    private func alignSpokenWords(
        heardWords: [HeardWord], progress: @escaping AlignmentEventHandler
    ) throws -> AlignmentResult {
        let memoryMode = options.memoryMode.rawValue
        let rf = reference.fine
        let sf = source.fine
        let sourceRMS = source.rms ?? []
        let fineHopSeconds = 0.01
        var heardBand: SearchBand?
        var coarseBand: SearchBand?
        let heard = try Self.trustedAnchors(
            wordList, wordMarks: wordMarks, heardWords: heardWords, seconds: recordingSeconds, options: options,
            progress: progress)
        if let anchors = heard.anchors {
            let band = corridor(anchors, rows: rf.frameCount, sourceFrames: sf.frameCount)
            heardBand = band
            // A long stretch without heard words grows with the square of its length. Past the cost of a search without
            // them, the coarse pass finds the way through it.
            let affordable = rf.frameCount * (2 * max(2, Int(options.fineRadiusSeconds / fineHopSeconds)) + 1)
            if band.cellCount > affordable, let coarseReference = reference.coarse, let coarseSource = source.coarse {
                let (rows, frames) = (coarseReference.frameCount, coarseSource.frameCount)
                let line = lineThrough(anchors, rows: rf.frameCount, sourceFrames: sf.frameCount)
                // Nor may the coarse pass cost more than both passes do without heard words.
                let ordinary = rows * (2 * max(2, Int(options.coarseRadiusSeconds / 0.08)) + 1)
                coarseBand = band.coarser(by: 8, rows: rows, sourceFrames: frames).limited(
                    to: affordable + ordinary, around: (0..<rows).map { line[min(rf.frameCount - 1, $0 * 8)] / 8 },
                    sourceFrames: frames)
            }
        }
        let path: [Int]
        if let heardBand, coarseBand == nil {
            progress(.finePass)
            progress(.diagnostic("[dtw] fine pass along the heard words: \(heardBand.cellCount) cells"))
            path = try dtwCheckpointed(rf, sf, band: heardBand, blockRows: 6000, progress: progress)
        } else if options.mode == .multipass {
            let coarseHop = 1280
            let coarseHopSeconds = Double(coarseHop) / 16000
            guard let coarseRef = reference.coarse, let coarseSrc = source.coarse else {
                throw AlignmentError.invalidInput("Coarse features are missing")
            }
            let coarseRadiusFrames = max(2, Int(options.coarseRadiusSeconds / coarseHopSeconds))
            progress(.coarsePass)
            progress(
                .diagnostic(
                    "[dtw] coarse pass: \(coarseRef.frameCount) × \(coarseSrc.frameCount), ±\(options.coarseRadiusSeconds)s; packed backpointers ~\((coarseRef.frameCount*(2*coarseRadiusFrames+1)+3)/4/1024/1024) MiB"
                ))
            let coarsePath =
                if let coarseBand {
                    try dtwCheckpointed(
                        coarseRef, coarseSrc, band: coarseBand, blockRows: 750, midpointPath: true, progress: progress)
                } else {
                    try alignDTW(
                        coarseRef, coarseSrc, radius: coarseRadiusFrames, blockRows: 750, midpointPath: true,
                        memoryMode: memoryMode, progress: progress)
                }
            let centers = interpolatedFineCenters(
                coarsePath: coarsePath, coarseHopSeconds: coarseHopSeconds, fineFrameCount: rf.frameCount,
                fineSourceFrameCount: sf.frameCount, fineHopSeconds: fineHopSeconds)
            let fineRadiusFrames = max(2, Int(options.fineRadiusSeconds / fineHopSeconds))
            progress(.finePass)
            progress(
                .diagnostic(
                    "[dtw] fine pass: \(rf.frameCount) × \(sf.frameCount), ±\(options.fineRadiusSeconds)s around coarse path; packed backpointers ~\((rf.frameCount*(2*fineRadiusFrames+1)+3)/4/1024/1024) MiB"
                ))
            if let heardBand {
                let band = heardBand.narrowed(to: centers, radius: fineRadiusFrames, sourceFrames: sf.frameCount)
                path = try dtwCheckpointed(rf, sf, band: band, blockRows: 6000, progress: progress)
            } else {
                path = try alignDTW(
                    rf, sf, radius: fineRadiusFrames, centers: centers, blockRows: 6000, memoryMode: memoryMode,
                    progress: progress)
            }
        } else {
            let radiusFrames = max(100, Int(options.singleRadiusSeconds / fineHopSeconds))
            progress(.finePass)
            progress(
                .diagnostic(
                    "[dtw] single pass: \(rf.frameCount) × \(sf.frameCount), ±\(options.singleRadiusSeconds)s; packed backpointers ~\((rf.frameCount*(2*radiusFrames+1)+3)/4/1024/1024) MiB"
                ))
            path = try alignDTW(
                rf, sf, radius: radiusFrames, blockRows: 6000, memoryMode: memoryMode, progress: progress)
        }
        var wordStarts = [Int?](repeating: nil, count: wordList.count)
        var phonemeEnds = [Int?](repeating: nil, count: wordList.count)
        for i in wordList.indices {
            let word = wordList[i]
            if let mark = wordMarks.first(where: {
                $0.range.location >= word.range.location && $0.range.location < NSMaxRange(word.range)
            }) {
                let frame = max(0, min(rf.frameCount - 1, Int(mark.time * 100)))
                wordStarts[i] = max(0, min(sf.frameCount - 1, path[frame]))
            }
            let inWord = phonemeMarks.filter {
                $0.range.location >= word.range.location && $0.range.location < NSMaxRange(word.range)
                    && !$0.symbol.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("_")
            }
            if let last = inWord.last {
                let following = phonemeMarks.first(where: { $0.time > last.time })?.time
                let phonemeDuration = following.map { min(0.25, max(0.03, $0 - last.time)) } ?? 0.12
                let endFrame = min(rf.frameCount - 1, Int((last.time + phonemeDuration) * 100))
                phonemeEnds[i] = max(0, min(sf.frameCount - 1, path[endFrame]))
            }
        }
        let interpolatedWordIndices = wordStarts.indices.filter { wordStarts[$0] == nil }
        for i in wordStarts.indices where wordStarts[i] == nil {
            let left = (0..<i).reversed().first(where: { wordStarts[$0] != nil })
            let right = ((i + 1)..<wordStarts.count).first(where: { wordStarts[$0] != nil })
            if let left, let right, let a = wordStarts[left], let b = wordStarts[right] {
                wordStarts[i] = a + (b - a) * (i - left) / (right - left)
            } else if let left, let a = wordStarts[left] {
                wordStarts[i] = a + max(1, wordList[i].text.count * 3)
            } else if let right, let b = wordStarts[right] {
                wordStarts[i] = max(0, b - max(1, wordList[i].text.count * 3))
            } else {
                wordStarts[i] = 0
            }
        }
        var adjustedStartWordIndices = [Int]()
        if wordStarts.count > 1 {
            for i in 1..<wordStarts.count {
                let minimum = (wordStarts[i - 1] ?? 0) + 1
                if (wordStarts[i] ?? 0) < minimum {
                    wordStarts[i] = minimum
                    adjustedStartWordIndices.append(i)
                }
            }
        }
        let tokens = wordList.enumerated().map { index, word -> AlignmentToken in
            let start = wordStarts[index] ?? 0
            let next = index + 1 < wordStarts.count ? wordStarts[index + 1] : nil
            let upper = min(sf.frameCount, next ?? start + max(8, word.range.length * 4))
            let fallback = max(start + 1, upper)
            let candidate = phonemeEnds[index].map { min(upper, max(start + 1, $0)) } ?? fallback
            let end = lastActiveFrame(sourceRMS, from: start, through: candidate) ?? candidate
            return AlignmentToken(
                word: word.text, range: word.range,
                startTime: Double(start) * 0.01, endTime: Double(end) * 0.01)
        }
        return AlignmentResult(
            tokens: tokens, heardShare: heard.share, isHeardUsed: heardBand != nil,
            interpolatedWordIndices: interpolatedWordIndices,
            adjustedStartWordIndices: adjustedStartWordIndices,
            phonemeEndWordCount: phonemeEnds.filter { $0 != nil }.count)
    }
}
