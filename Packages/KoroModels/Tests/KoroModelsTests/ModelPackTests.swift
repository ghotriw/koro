import Foundation
import Testing

@testable import KoroModels

private let rev = String(repeating: "0123456789", count: 4)

private func json(files: [(String, Int)], revision: String = rev, id: String = "kokoro") -> Data {
    let object: [String: Any] = [
        "id": id, "repository": "ghotriw/koro-kokoro-coreml", "revision": revision,
        "files": files.map { ["path": $0.0, "size": $0.1, "sha256": String(repeating: "0", count: 64)] },
    ]
    return try! JSONSerialization.data(withJSONObject: object)
}

@Test func validManifestDecodesAndSumsSizes() throws {
    let pack = try ModelPack.decode(json(files: [("a/b.bin", 10), ("c.json", 5)]))
    #expect(pack.totalBytes == 15)
}

@Test(arguments: ["../x", "/abs", "a/../b", "", "a//b", "a/./b"])
func unsafePathsAreRejected(path: String) {
    #expect(throws: ModelStoreError.self) { try ModelPack.decode(json(files: [(path, 1)])) }
}

@Test(arguments: ["", "..", "a/b", ".staging"])
func unsafePackIDsAreRejected(id: String) {
    #expect(throws: ModelStoreError.self) { try ModelPack.decode(json(files: [("a", 1)], id: id)) }
}

@Test func duplicatePathsAreRejected() {
    #expect(throws: ModelStoreError.self) { try ModelPack.decode(json(files: [("a.bin", 1), ("a.bin", 2)])) }
}

@Test(arguments: ["abc", String(repeating: "g", count: 40)])
func shortOrNonHexRevisionIsRejected(revision: String) {
    #expect(throws: ModelStoreError.self) { try ModelPack.decode(json(files: [("a", 1)], revision: revision)) }
}

@Test func zeroSizeIsRejected() {
    #expect(throws: ModelStoreError.self) { try ModelPack.decode(json(files: [("a", 0)])) }
}

@Test func fileURLsEncodeSpacesHashAndQuestionMark() throws {
    let pack = try ModelPack.decode(json(files: [("dir with space/a#b?.bin", 1)]))
    #expect(
        pack.url(for: pack.files[0]).absoluteString
            == "https://huggingface.co/ghotriw/koro-kokoro-coreml/resolve/\(rev)/dir%20with%20space/a%23b%3F.bin")
}

@Test(arguments: [".installed", "a.verified", "b/c.resume", "d.download"])
func pathsThatCollideWithServiceFilesAreRejected(path: String) {
    #expect(throws: ModelStoreError.self) { try ModelPack.decode(json(files: [(path, 1)])) }
}

@Test func discoverSkipsInvalidManifests() throws {
    let folder = URL.temporaryDirectory.appending(path: "\(UUID().uuidString).bundle")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    try json(files: [("a", 1)]).write(to: folder.appending(path: "kokoro.modelpack.json"))
    try Data("{}".utf8).write(to: folder.appending(path: "broken.modelpack.json"))
    try json(files: [("a", 1)], id: "other").write(to: folder.appending(path: "other.json"))
    #expect(ModelPack.discover(in: try #require(Bundle(url: folder))).map(\.id) == ["kokoro"])
}
