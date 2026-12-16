import Foundation
import Testing
@testable import Koro

@Test func manifestNamesTheVoicesBeforeTheDownload() {
    let files = ["coreml/revision.txt", "voices/bm_george.bin", "voices/af_heart.bin", "kokoro-vocab.json"]
    #expect(TTSService.kokoroVoices(manifestFiles: files, directory: nil).map(\.id) == ["bm_george", "af_heart"])
}

/// `KORO_MODEL_KOKORO_DIR` points at a local pack in a build that has no manifest yet.
@Test func localPackWithoutAManifestListsItsVoices() throws {
    let pack = URL.temporaryDirectory.appending(path: "pack-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: pack) }
    try FileManager.default.createDirectory(at: pack.appending(path: "voices"), withIntermediateDirectories: true)
    try Data().write(to: pack.appending(path: "voices/af_sky.bin"))
    #expect(TTSService.kokoroVoices(manifestFiles: nil, directory: pack).map(\.id) == ["af_sky"])
    #expect(TTSService.kokoroVoices(manifestFiles: nil, directory: nil).isEmpty)
}
