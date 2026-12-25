import Foundation
import KoroKokoro
import Testing

@testable import KokoroPipeline

// Opt-in: renders fixed inputs with one model pack, one process per pack,
// so two packs can be compared from the written audio.
// KORO_RENDER_PACK=<dir> KORO_RENDER_OUT=<dir>
private let environment = ProcessInfo.processInfo.environment

@Test(.enabled(if: environment["KORO_RENDER_PACK"] != nil))
func renderFixedInputsWithOneModelSet() throws {
    let pack = URL(fileURLWithPath: environment["KORO_RENDER_PACK"]!)
    let models = pack.appendingPathComponent("coreml")
    let out = URL(fileURLWithPath: environment["KORO_RENDER_OUT"]!)
    try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
    let voice = try VoiceTable.decode(Data(contentsOf: pack.appendingPathComponent("voices/af_heart.bin")))
    struct Config: Decodable { let vocab: [String: Int32] }
    let vocab = try JSONDecoder().decode(
        Config.self, from: Data(contentsOf: pack.appendingPathComponent("kokoro-vocab.json"))
    ).vocab
    struct Weights: Decodable {
        let linearWeights: [Float]
        let linearBias: Float

        enum CodingKeys: String, CodingKey {
            case linearWeights = "linear_weights"
            case linearBias = "linear_bias"
        }
    }
    let weights = try JSONDecoder().decode(
        Weights.self, from: Data(contentsOf: pack.appendingPathComponent("hnsf_weights.json")))
    let cache = URL.cachesDirectory.appendingPathComponent("Koro/Kokoro/render-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: cache) }

    let sentence = "ðə kwˈɪk bɹˈWn fˈɑks ʤˈʌmpt ˌOvəɹ ðə lˈAzi dˈɔɡ, ənd ðə dˈɔɡ slˈɛpt ˈɔn. "
    let cases: [(repeats: Int, speed: Float)] = [(1, 1), (2, 1), (3, 1), (3, 0.5)]
    for hybrid in [true, false] {
        let pipeline = try KokoroPipeline(
            modelsDirectory: models, linearWeights: weights.linearWeights,
            linearBias: weights.linearBias, compiledModelCache: cache)
        pipeline.permitsHybrid = hybrid
        for (repeats, speed) in cases {
            let phonemes = String(String(repeating: sentence, count: repeats).dropLast())
            let ids = [Int32(0)] + phonemes.unicodeScalars.compactMap { vocab[String($0)] } + [0]
            let style = Array(voice[((ids.count - 3) * 256)..<((ids.count - 2) * 256)])
            let mask = [Int32](repeating: 1, count: ids.count)
            let start = Date()
            _ = try pipeline.synthesize(inputIds: ids, attentionMask: mask, refS: style, speed: speed)
            let first = Date().timeIntervalSince(start)
            let result = try pipeline.synthesize(inputIds: ids, attentionMask: mask, refS: style, speed: speed)
            let name = "\(hybrid ? "hybrid" : "folded")-\(ids.count)-\(speed)"
            try result.audio.withUnsafeBufferPointer { Data(buffer: $0) }.write(
                to: out.appendingPathComponent(name + ".f32"))
            print(
                "render \(name) path=\(result.generatorPath) bucket=\(result.bucketSeconds)s "
                    + "audio=\(String(format: "%.2f", result.audioDurationSeconds))s first=\(String(format: "%.3f", first))s "
                    + "warm=\(String(format: "%.3f", result.wallTimeSeconds))s")
            #expect(result.generatorPath == (hybrid && result.bucketSeconds >= 7 ? "hybrid" : "folded"))
        }
    }
}
