import Foundation
import Testing
@testable import KokoroPipeline
@testable import KoroKokoro

// Opt-in: KORO_KOKORO_PACK=<assembled or installed pack dir>
private let pack = ProcessInfo.processInfo.environment["KORO_KOKORO_PACK"].map { URL(fileURLWithPath: $0) }

@Test(.enabled(if: pack != nil))
func packHasT256AndAllowsLongPasses() throws {
    let pack = pack!
    for name in ["ane_front", "back"] {
        let path = pack.appendingPathComponent("coreml/kokoro_duration_\(name)_t256.mlpackage").path
        #expect(FileManager.default.fileExists(atPath: path))
    }
    let cache = URL.temporaryDirectory.appendingPathComponent("KoroKokoro-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: cache) }
    let voice = try VoiceTable.decode(Data(contentsOf: pack.appendingPathComponent("voices/af_heart.bin")))
    let model = try CoreMLVoice(voice: voice, pack: pack, compiledModelCache: cache)
    #expect(model.maximumPhonemesPerPass == 254)
}

@Test(.enabled(if: pack != nil))
func packOffersTheTwentyEightEnglishVoices() {
    let voices = CoreMLVoice.voiceIDs(in: pack!)
    #expect(voices.count == 28)
    #expect(voices.contains("af_sarah"))
}

@Test(.enabled(if: pack != nil))
func packProvidesBothFoldedVariantsForEveryBucket() throws {
    let models = pack!.appendingPathComponent("coreml")
    for native in [true, false] {
        let expected = native ? PipelineConstants.foldedNativeMultifunctionPackage
                              : PipelineConstants.foldedPolyMultifunctionPackage
        let sources = try FoldedSource.resolve(buckets: PipelineConstants.defaultBuckets, nativeSin: native,
                                               exists: { FileManager.default.fileExists(atPath: models.appendingPathComponent($0).path) },
                                               open: { name in
            #expect(name == expected)
            return try MultifunctionPackage.open(at: models.appendingPathComponent(name))
        })
        for sec in PipelineConstants.defaultBuckets {
            switch sources[sec] {
            case .merged(let package):
                #expect(package.packageURL.lastPathComponent == expected)
            case .separate(let name):
                #expect(name == PipelineConstants.foldedGeneratorPackage(bucketSec: sec, poly: !native))
            case nil:
                Issue.record("Missing folded bucket \(sec)s")
            }
        }
    }
}
