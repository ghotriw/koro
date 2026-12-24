import Foundation
import Testing

@testable import Koro
@testable import KoroLibrary

@Test func manifestNamesTheVoicesBeforeTheDownload() {
    let files = ["coreml/revision.txt", "voices/bm_george.bin", "voices/af_heart.bin", "kokoro-vocab.json"]
    #expect(SpeechEngines.kokoroVoices(manifestFiles: files, directory: nil).map(\.id) == ["bm_george", "af_heart"])
}

/// `KORO_MODEL_KOKORO_DIR` points at a local pack in a build that has no manifest yet.
@Test func localPackWithoutAManifestListsItsVoices() throws {
    let pack = URL.temporaryDirectory.appending(path: "pack-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: pack) }
    try FileManager.default.createDirectory(at: pack.appending(path: "voices"), withIntermediateDirectories: true)
    try Data().write(to: pack.appending(path: "voices/af_sky.bin"))
    #expect(SpeechEngines.kokoroVoices(manifestFiles: nil, directory: pack).map(\.id) == ["af_sky"])
    #expect(SpeechEngines.kokoroVoices(manifestFiles: nil, directory: nil).isEmpty)
}

@Test func phononManifestNamesTheNarratorVoicesBeforeTheDownload() {
    let files = [
        "bundle.json", "voices/Zoey.safetensors", "voices/Captain Silas Blackwater.safetensors",
        "flow-c1200.mlpackage/Manifest.json",
    ]
    let voices = PhononVoices.voices(manifestFiles: files, directory: nil)
    #expect(voices.map(\.id) == ["phonon:Zoey"])
    #expect(voices.map(\.flag) == ["🇺🇸"])
}

/// `KORO_MODEL_PHONON_DIR` points at a local pack in a build that has no manifest yet.
@Test func localPhononPackWithoutAManifestListsItsBundleVoices() throws {
    let pack = URL.temporaryDirectory.appending(path: "phonon-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: pack) }
    try FileManager.default.createDirectory(at: pack, withIntermediateDirectories: true)
    try Data(#"{"voices": ["Maeve", "Alfie"], "files": []}"#.utf8).write(to: pack.appending(path: "bundle.json"))
    #expect(PhononVoices.voices(manifestFiles: nil, directory: pack).map(\.name) == ["Alfie", "Maeve"])
    #expect(PhononVoices.voices(manifestFiles: nil, directory: nil).isEmpty)
}
