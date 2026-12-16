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

@Test func foldedSelectionFillsMissingNativeBucketsFromPolynomialModels() {
    let directory = URL(fileURLWithPath: "/models")
    let sources = FoldedSource.resolve(
        buckets: [3, 7, 10], nativeSin: true,
        exists: {
            $0 == "kokoro_generator_fold_poly_7s.mlpackage"
        },
        open: { name in
            let url = directory.appendingPathComponent(name)
            let native = name == PipelineConstants.foldedNativeMultifunctionPackage
            return MultifunctionPackage(
                packageURL: url, compiledURL: url,
                functionNames: native ? ["bucket_3s"] : ["bucket_7s", "bucket_10s"])
        })
    guard case .merged(let native) = sources[3], case .separate(let separate) = sources[7],
        case .merged(let poly) = sources[10]
    else {
        Issue.record("Missing folded generator or incorrect package layout")
        return
    }
    #expect(native.packageURL.lastPathComponent == PipelineConstants.foldedNativeMultifunctionPackage)
    #expect(separate == "kokoro_generator_fold_poly_7s.mlpackage")
    #expect(poly.packageURL.lastPathComponent == PipelineConstants.foldedPolyMultifunctionPackage)
}
