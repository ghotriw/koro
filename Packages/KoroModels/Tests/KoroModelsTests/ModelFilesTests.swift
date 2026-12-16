import CryptoKit
import Foundation
import Testing
@testable import KoroModels

func sha256Hex(_ data: Data) -> String {
    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
}

func makePack(_ contents: [String: Data], id: String = "kokoro",
              revision: String = String(repeating: "a", count: 40)) -> ModelPack {
    ModelPack(id: id, repository: "ghotriw/koro-kokoro-coreml", revision: revision,
              files: contents.sorted { $0.key < $1.key }.map {
                  .init(path: $0.key, size: Int64($0.value.count), sha256: sha256Hex($0.value))
              })
}

func write(_ data: Data, to url: URL) throws {
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try data.write(to: url)
}

func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }

/// A throwaway root and caches folder.
struct Sandbox {
    let base = URL.temporaryDirectory.appending(path: "KoroModels-\(UUID().uuidString)")
    var root: URL { base.appending(path: "Models") }
    var caches: URL { base.appending(path: "Caches") }

    func files(capacity: Int64 = .max) throws -> ModelFiles {
        try ModelFiles(root: root, cachesRoot: caches) { _ in capacity }
    }
}

private let contents = ["a.bin": Data("aaaa".utf8), "sub/b.bin": Data("bbbbbb".utf8)]

private func install(_ pack: ModelPack, _ files: ModelFiles) throws {
    for (path, data) in contents { try write(data, to: files.stagingDirectory(pack).appending(path: path)) }
    try files.finalize(pack)
}

@Test func installedRequiresMarkerAndEveryFile() throws {
    let files = try Sandbox().files()
    let pack = makePack(contents)
    let target = files.installDirectory(pack)
    for (path, data) in contents { try write(data, to: target.appending(path: path)) }
    #expect(!files.isInstalled(pack))
    try write(Data(pack.revision.utf8), to: target.appending(path: ".installed"))
    #expect(files.isInstalled(pack))
    try FileManager.default.removeItem(at: target.appending(path: "sub/b.bin"))
    #expect(!files.isInstalled(pack))
}

@Test func verifiedBytesCountOnlyFilesWithMatchingStamp() throws {
    let files = try Sandbox().files()
    let pack = makePack(contents)
    for (path, data) in contents { try write(data, to: files.stagingDirectory(pack).appending(path: path)) }
    #expect(files.verifiedBytes(pack) == 0)
    try files.verify(pack.files[0], of: pack)
    #expect(files.verifiedBytes(pack) == 4)
    #expect(files.missingFiles(pack).map(\.path) == ["sub/b.bin"])
}

@Test func checksumMismatchDeletesTheFile() throws {
    let files = try Sandbox().files()
    let pack = makePack(contents)
    let url = files.stagingDirectory(pack).appending(path: "a.bin")
    try write(Data("zzzz".utf8), to: url)
    #expect(throws: ModelStoreError.checksumMismatch(path: "a.bin")) { try files.verify(pack.files[0], of: pack) }
    #expect(!exists(url))
}

@Test func finalizeStripsServiceFilesAndReplacesLeftovers() throws {
    let files = try Sandbox().files()
    let pack = makePack(contents)
    let staging = files.stagingDirectory(pack)
    let target = files.installDirectory(pack)
    try write(Data("junk".utf8), to: target.appending(path: "junk"))
    for suffix in [".verified", ".resume", ".download"] {
        try write(Data(), to: staging.appending(path: "sub/b.bin" + suffix))
    }
    try install(pack, files)
    let left = try #require(FileManager.default.subpaths(atPath: target.path)).sorted()
    #expect(left == [".installed", "a.bin", "sub", "sub/b.bin"])
    #expect(!exists(staging))
}

@Test func staleRevisionsOfKnownModelsAreRemoved() throws {
    let box = Sandbox()
    let files = try box.files()
    let pack = makePack(contents)
    let old = makePack(contents, revision: String(repeating: "b", count: 40))
    for each in [pack, old] {
        try install(each, files)
        try write(Data("x".utf8), to: files.stagingDirectory(each).appending(path: "a.bin"))
        try write(Data("x".utf8), to: files.cacheDirectory(each).appending(path: "compiled"))
    }
    files.removeStale(current: [pack])
    #expect(files.isInstalled(pack))
    #expect(exists(files.stagingDirectory(pack)))
    #expect(exists(files.cacheDirectory(pack)))
    #expect(!exists(files.installDirectory(old)))
    #expect(!exists(files.stagingDirectory(old)))
    #expect(!exists(files.cacheDirectory(old)))
}

/// A manifest that is missing from one build or fails to parse must not cost the download.
@Test(arguments: [[], [makePack(contents)]])
func modelsWithoutAManifestAreKept(current: [ModelPack]) throws {
    let files = try Sandbox().files()
    let other = makePack(contents, id: "other")
    try install(other, files)
    try write(Data("x".utf8), to: files.stagingDirectory(other).appending(path: "a.bin"))
    try write(Data("x".utf8), to: files.cacheDirectory(other).appending(path: "compiled"))
    files.removeStale(current: current)
    #expect(files.isInstalled(other))
    #expect(exists(files.stagingDirectory(other)))
    #expect(exists(files.cacheDirectory(other)))
}

@Test func removeDeletesInstallStagingAndCache() throws {
    let box = Sandbox()
    let files = try box.files()
    let pack = makePack(contents)
    let old = makePack(contents, revision: String(repeating: "b", count: 40))
    try install(pack, files)
    try write(Data("x".utf8), to: files.stagingDirectory(old).appending(path: "a.bin"))
    try write(Data("x".utf8), to: files.cacheDirectory(old).appending(path: "compiled"))
    try files.remove(pack)
    #expect(!exists(box.root.appending(path: "kokoro")))
    #expect(!exists(files.stagingDirectory(old)))
    #expect(!exists(box.caches.appending(path: "kokoro")))
}

@Test func spaceCheckCountsOnlyWhatIsLeftWithMargin() throws {
    let box = Sandbox()
    let done = Data(count: 400), left = Data(count: 600)
    let pack = makePack(["done": done, "left": left])
    let short = try box.files(capacity: 719)
    try write(done, to: short.stagingDirectory(pack).appending(path: "done"))
    try short.verify(pack.files[0], of: pack)
    #expect(throws: ModelStoreError.insufficientSpace(required: 720)) { try short.ensureSpace(for: pack) }
    try box.files(capacity: 720).ensureSpace(for: pack)
}

@Test func rootIsExcludedFromBackup() throws {
    let box = Sandbox()
    _ = try box.files()
    #expect(try box.root.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true)
}
