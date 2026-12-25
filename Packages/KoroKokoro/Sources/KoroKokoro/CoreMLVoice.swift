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
        let linearWeights: [Float]
        let linearBias: Float

        enum CodingKeys: String, CodingKey {
            case linearWeights = "linear_weights"
            case linearBias = "linear_bias"
        }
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
            return root.appendingPathComponent("BART")
        }
    }

    public var permitsHybrid: Bool {
        get { pipeline.permitsHybrid }
        set { pipeline.permitsHybrid = newValue }
    }

    /// Voice ids in a model pack, for `voices/<id>.bin`.
    public static func voiceIDs(in pack: URL) -> [String] {
        let files =
            (try? FileManager.default.contentsOfDirectory(
                atPath: pack.appendingPathComponent("voices").path)) ?? []
        return files.filter { $0.hasSuffix(".bin") }.map { String($0.dropLast(4)) }.sorted()
    }

    /// - Parameters:
    ///   - pack: an installed model pack with `coreml/`, `kokoro-vocab.json` and `hnsf_weights.json`.
    ///   - compiledModelCache: where compiled models are kept; it belongs to this pack revision.
    public init(voice: [Float], pack: URL, compiledModelCache: URL) throws {
        let decoder = JSONDecoder()
        let weights = try decoder.decode(
            Weights.self, from: Data(contentsOf: pack.appendingPathComponent("hnsf_weights.json")))
        vocab = try decoder.decode(
            Config.self, from: Data(contentsOf: pack.appendingPathComponent("kokoro-vocab.json"))
        ).vocab
        self.voice = voice
        pipeline = try KokoroPipeline(
            modelsDirectory: pack.appendingPathComponent("coreml"),
            linearWeights: weights.linearWeights, linearBias: weights.linearBias,
            compiledModelCache: compiledModelCache)
        guard !pipeline.availableBucketSeconds().isEmpty else { throw PipelineError.noBucketAvailable }
        // Reserve BOS and EOS, including on installations with only the original t128 pair.
        guard let capacity = pipeline.durationModelChoices().map(\.tokenLength).max(), capacity > 2 else {
            throw PipelineError.modelContractMismatch("Missing duration token capacity")
        }
        chunkLimit = min(254, capacity - 2)
    }

    var maximumPhonemesPerPass: Int { chunkLimit }

    /// Throws `TextChunk.Failure.noPhonemes` only when `words` has nothing to say, before any `emit`.
    /// - Parameter permitsHybrid: read before every model pass (nil keeps `permitsHybrid`), so a
    ///   long paragraph stops using Metal as soon as the app leaves the foreground.
    public func render(
        _ words: [TextChunk.Word], speed: Float, permitsHybrid: (() -> Bool)? = nil,
        emit: ([Float], [TimedWord]) throws -> Void
    ) throws {
        try renderPasses(words, speed: speed, permitsHybrid: permitsHybrid) { audio, marks, _ in
            try emit(audio, marks)
        }
    }

    /// The source end travels with the word through compound joining and bucket retries.
    public func renderPasses(
        _ words: [TextChunk.Word], speed: Float, permitsHybrid: (() -> Bool)? = nil,
        emit: ([Float], [TimedWord], Int) throws -> Void
    ) throws {
        try render(words, speed: speed, permitsHybrid: permitsHybrid, half: false, emit: emit)
    }

    private func render(
        _ words: [TextChunk.Word], speed: Float, permitsHybrid: (() -> Bool)?, half: Bool,
        emit: ([Float], [TimedWord], Int) throws -> Void
    ) throws {
        let parts: [TextChunk]
        do {
            parts = try TextChunk.split(words, vocab: vocab, limit: chunkLimit)
        } catch TextChunk.Failure.noPhonemes where half {
            return  // This half of an oversized pass is punctuation or symbols only; the other half speaks.
        }
        for part in parts {
            try Task.checkCancellation()
            if let permitsHybrid { pipeline.permitsHybrid = permitsHybrid() }
            let start = Date()
            let result: SynthesisResult
            do {
                result = try pipeline.synthesize(
                    inputIds: part.ids,
                    attentionMask: Array(repeating: 1, count: part.ids.count),
                    refS: part.style(from: voice), speed: speed)
            } catch PipelineError.noBucketAvailable where part.words.count > 1 {
                let mid = part.words.count / 2
                try render(
                    Array(part.words[..<mid]), speed: speed, permitsHybrid: permitsHybrid, half: true, emit: emit)
                try render(
                    Array(part.words[mid...]), speed: speed, permitsHybrid: permitsHybrid, half: true, emit: emit)
                continue
            }
            let elapsed = Date().timeIntervalSince(start)
            Self.log.info(
                "Kokoro \(result.generatorPath, privacy: .public) bucket=\(result.bucketSeconds)s audio=\(result.audioDurationSeconds)s wall=\(elapsed)s generator=\(result.timings.generatorCoreML)s"
            )
            guard !result.audio.isEmpty, result.audio.allSatisfy(\.isFinite) else {
                throw PipelineError.modelContractMismatch("Invalid audio")
            }
            try emit(
                result.audio, part.timings(frames: result.tokenDurationFrames, samples: result.audio.count),
                part.words.last!.sourceEnd)
        }
    }
}
