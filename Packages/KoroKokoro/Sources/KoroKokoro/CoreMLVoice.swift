import Foundation
import KokoroPipeline
import OSLog

public struct WordSpan: Sendable {
    let text: String
    let tokenStart: Int
    let tokenEnd: Int
}

public struct TimedWord: Sendable {
    public let text: String
    public let start: Double
    public let end: Double
}

extension TextChunk {
    func timings(frames: [Int], samples: Int) throws -> [TimedWord] {
        guard frames.count == ids.count, frames.allSatisfy({ $0 >= 0 }) else {
            throw PipelineError.modelContractMismatch("Invalid token durations")
        }
        var positions = [0]
        for frame in frames {
            positions.append(positions.last! + frame * PipelineConstants.samplesPerDurationFrame)
        }
        func time(_ index: Int) -> Double {
            Double(min(samples, positions[index])) / Double(PipelineConstants.sampleRate)
        }
        return spans.map {
            TimedWord(text: $0.text, start: time($0.tokenStart), end: time($0.tokenEnd))
        }
    }
}

/// Confined to the synthesis actor for the lifetime of a chapter.
public final class CoreMLVoice {
    private struct Weights: Decodable {
        let linear_weights: [Float]
        let linear_bias: Float
    }
    private struct Config: Decodable { let vocab: [String: Int32] }

    private static let log = Logger(subsystem: "com.koro.tts", category: "synthesis")
    private let pipeline: KokoroPipeline
    private let chunkLimit: Int
    private let voice: [Float]
    private let vocab: [String: Int32]

    public static var pronunciationModels: URL {
        get throws {
            guard let root = Bundle.module.resourceURL else { throw CocoaError(.fileNoSuchFile) }
            return root.appendingPathComponent("Models/BART")
        }
    }

    public var permitsHybrid: Bool {
        get { pipeline.permitsHybrid }
        set { pipeline.permitsHybrid = newValue }
    }

    public init(voice: [Float], config: URL) throws {
        guard let root = Bundle.module.resourceURL,
              let weightsURL = Bundle.module.url(forResource: "hnsf_weights", withExtension: "json") else {
            throw CocoaError(.fileNoSuchFile)
        }
        let models = root.appendingPathComponent("Models/coreml")
        let revision = try String(contentsOf: models.appendingPathComponent("revision.txt"), encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard revision.count == 40, revision.allSatisfy(\.isHexDigit) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let decoder = JSONDecoder()
        let weights = try decoder.decode(Weights.self, from: Data(contentsOf: weightsURL))
        vocab = try decoder.decode(Config.self, from: Data(contentsOf: config)).vocab
        self.voice = voice
        let cache = URL.cachesDirectory.appendingPathComponent("Koro/Kokoro/\(revision)")
        pipeline = try KokoroPipeline(modelsDirectory: models, linearWeights: weights.linear_weights,
                                      linearBias: weights.linear_bias, compiledModelCache: cache)
        guard !pipeline.availableBucketSeconds().isEmpty else { throw PipelineError.noBucketAvailable }
        // Reserve BOS and EOS, including on installations with only the original t128 pair.
        guard let capacity = pipeline.durationModelChoices().map(\.tokenLength).max(), capacity > 2 else {
            throw PipelineError.modelContractMismatch("Missing duration token capacity")
        }
        chunkLimit = min(254, capacity - 2)
    }

    public func render(_ words: [TextChunk.Word], speed: Float,
                       emit: ([Float], [TimedWord]) throws -> Void) throws {
        for part in try TextChunk.split(words, vocab: vocab, limit: chunkLimit) {
            try Task.checkCancellation()
            let start = Date()
            let result: SynthesisResult
            do {
                result = try pipeline.synthesize(inputIds: part.ids,
                    attentionMask: Array(repeating: 1, count: part.ids.count),
                    refS: part.style(from: voice), speed: speed)
            } catch PipelineError.noBucketAvailable where part.words.count > 1 {
                let mid = part.words.count / 2
                try render(Array(part.words[..<mid]), speed: speed, emit: emit)
                try render(Array(part.words[mid...]), speed: speed, emit: emit)
                continue
            }
            let elapsed = Date().timeIntervalSince(start)
            Self.log.info("Kokoro \(result.generatorPath, privacy: .public) bucket=\(result.bucketSeconds)s audio=\(result.audioDurationSeconds)s wall=\(elapsed)s generator=\(result.timings.generatorCoreML)s")
            guard !result.audio.isEmpty, result.audio.allSatisfy(\.isFinite) else {
                throw PipelineError.modelContractMismatch("Invalid audio")
            }
            try emit(result.audio, part.timings(frames: result.tokenDurationFrames, samples: result.audio.count))
        }
    }
}
