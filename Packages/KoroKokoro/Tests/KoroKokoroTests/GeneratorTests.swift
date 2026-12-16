import Foundation
import Testing
@testable import KokoroPipeline

@Test func shorterClipsReuseTheLoadedHybridWithoutChangingTheShortClipPath() {
    let loaded = FoldGeometry(rows: 3, core: 224, halo: 8)
    #expect(HybridGenerator.canReuse(loaded, bucketSec: 7, xPreFrames: 422))
    #expect(HybridGenerator.canReuse(loaded, bucketSec: 10, xPreFrames: 672))
    #expect(!HybridGenerator.canReuse(loaded, bucketSec: 10, xPreFrames: 674))
    #expect(!HybridGenerator.canReuse(loaded, bucketSec: 3, xPreFrames: 200))
}

private let pack = ProcessInfo.processInfo.environment["KORO_KOKORO_PACK"]

@Test(.enabled(if: pack != nil))
func packDecoderCoversEveryBucketWithoutDuplicatePackages() throws {
    let models = URL(fileURLWithPath: pack!).appendingPathComponent("coreml")
    let merged = try MultifunctionPackage.open(
        at: models.appendingPathComponent(PipelineConstants.decoderPreMultifunctionPackage))
    for seconds in PipelineConstants.defaultBuckets {
        let path = models.appendingPathComponent("kokoro_decoder_pre_\(seconds)s.mlpackage").path
        let separate = FileManager.default.fileExists(atPath: path)
        #expect(separate == (merged == nil))
        if let merged {
            let name = PipelineConstants.decoderPreFunctionName(bucketSec: seconds)
            let model = try merged.load(function: name, computeUnits: .cpuOnly)
            #expect(model.modelDescription.outputDescriptionsByName["x_pre"] != nil)
        }
    }
}
