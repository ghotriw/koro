import CryptoKit
import Foundation

/// Where model packs live on disk and how a download becomes an installed pack.
public struct ModelFiles: Sendable {
    let root: URL
    let cachesRoot: URL
    private let availableCapacity: @Sendable (URL) throws -> Int64

    public init(root: URL, cachesRoot: URL,
                availableCapacity: @Sendable @escaping (URL) throws -> Int64 = ModelFiles.systemCapacity) throws {
        self.root = root
        self.cachesRoot = cachesRoot
        self.availableCapacity = availableCapacity
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        // Models are downloadable again, so they stay out of iCloud backups.
        var excluded = root
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try excluded.setResourceValues(values)
    }

    public static let systemCapacity: @Sendable (URL) throws -> Int64 = { url in
        let values = try url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        return values.volumeAvailableCapacityForImportantUsage ?? .max
    }

    // MARK: Paths

    private var stagingRoot: URL { root.appending(path: ".staging", directoryHint: .isDirectory) }

    public func installDirectory(_ pack: ModelPack) -> URL {
        root.appending(path: "\(pack.id)/\(pack.revision)", directoryHint: .isDirectory)
    }

    public func stagingDirectory(_ pack: ModelPack) -> URL {
        stagingRoot.appending(path: "\(pack.id)-\(pack.revision)", directoryHint: .isDirectory)
    }

    public func cacheDirectory(_ pack: ModelPack) -> URL {
        cachesRoot.appending(path: "\(pack.id)/\(pack.revision)", directoryHint: .isDirectory)
    }

    // MARK: State

    /// Cheap enough for launch: hashes were checked before the marker was written.
    public func isInstalled(_ pack: ModelPack) -> Bool {
        let directory = installDirectory(pack)
        let marker = try? String(contentsOf: directory.appending(path: ModelPack.marker), encoding: .utf8)
        return marker == pack.revision
            && pack.files.allSatisfy { exists(directory.appending(path: $0.path)) }
    }

    func isVerified(_ file: ModelPack.File, of pack: ModelPack) -> Bool {
        let url = stagingDirectory(pack).appending(path: file.path)
        let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size]) as? Int64
        let stamp = try? String(contentsOfFile: url.path + ".verified", encoding: .utf8)
        return size == file.size && stamp == file.sha256
    }

    public func verifiedBytes(_ pack: ModelPack) -> Int64 {
        pack.files.filter { isVerified($0, of: pack) }.reduce(0) { $0 + $1.size }
    }

    public func missingFiles(_ pack: ModelPack) -> [ModelPack.File] {
        pack.files.filter { !isVerified($0, of: pack) }
    }

    // MARK: Installing

    /// Hashes a staged file; a match is remembered, a mismatch deletes the file.
    public func verify(_ file: ModelPack.File, of pack: ModelPack) throws {
        let url = stagingDirectory(pack).appending(path: file.path)
        var hash = SHA256()
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        while let block = try handle.read(upToCount: 1 << 20), !block.isEmpty {
            hash.update(data: block)
        }
        let digest = hash.finalize().map { String(format: "%02x", $0) }.joined()
        guard digest == file.sha256 else {
            try FileManager.default.removeItem(at: url)
            throw ModelStoreError.checksumMismatch(path: file.path)
        }
        try Data(file.sha256.utf8).write(to: URL(filePath: url.path + ".verified"), options: .atomic)
    }

    public func ensureSpace(for pack: ModelPack) throws {
        let required = (pack.totalBytes - verifiedBytes(pack)) * 6 / 5
        if try availableCapacity(root) < required {
            throw ModelStoreError.insufficientSpace(required: required)
        }
    }

    /// Turns a fully verified staging folder into the installed revision with one move.
    public func finalize(_ pack: ModelPack) throws {
        let manager = FileManager.default
        let staging = stagingDirectory(pack)
        let target = installDirectory(pack)
        for path in manager.subpaths(atPath: staging.path) ?? []
        where ModelPack.serviceSuffixes.contains(where: path.hasSuffix) {
            try manager.removeItem(at: staging.appending(path: path))
        }
        try Data(pack.revision.utf8).write(to: staging.appending(path: ModelPack.marker), options: .atomic)
        if exists(target) { try manager.removeItem(at: target) }
        try manager.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        try manager.moveItem(at: staging, to: target)
    }

    // MARK: Cleaning up

    /// Deletes everything that is not the current revision of a known pack.
    public func removeStale(current packs: [ModelPack]) {
        let revisions = Dictionary(packs.map { ($0.id, $0.revision) }, uniquingKeysWith: { first, _ in first })
        for base in [root, cachesRoot] {
            for id in children(base) where id != stagingRoot.lastPathComponent {
                let folder = base.appending(path: id)
                guard let revision = revisions[id] else {
                    try? FileManager.default.removeItem(at: folder)
                    continue
                }
                for other in children(folder) where other != revision {
                    try? FileManager.default.removeItem(at: folder.appending(path: other))
                }
            }
        }
        let current = Set(packs.map { stagingDirectory($0).lastPathComponent })
        for name in children(stagingRoot) where !current.contains(name) {
            try? FileManager.default.removeItem(at: stagingRoot.appending(path: name))
        }
    }

    /// Frees everything this pack owns, whatever its revision.
    public func remove(_ pack: ModelPack) throws {
        var folders = [root.appending(path: pack.id), cachesRoot.appending(path: pack.id)]
        folders += children(stagingRoot)
            .filter { $0.hasPrefix(pack.id + "-") && $0.count == pack.id.count + 41 }
            .map { stagingRoot.appending(path: $0) }
        for folder in folders where exists(folder) {
            try FileManager.default.removeItem(at: folder)
        }
    }

    private func children(_ folder: URL) -> [String] {
        (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
    }

    private func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }
}
