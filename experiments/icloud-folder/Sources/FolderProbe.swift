import CryptoKit
import Foundation

/// What one device says in the shared folder. Only that device writes its marker.
struct Marker: Codable, Equatable {
    var deviceID: UUID
    var deviceName: String
    /// Changes with every "Write marker": another device proves it read this very value by repeating it in `seen`.
    var nonce: UUID
    var generation: Int
    var writtenAt: Date
    var build: String
    /// The nonce last read from each other device.
    var seen: [String: UUID] = [:]
}

struct ProbeError: LocalizedError {
    let errorDescription: String?
    init(_ text: String) { errorDescription = text }
}

/// File operations of the probe. All block, so they run off the main thread.
struct FolderProbe: Sendable {
    let root: URL
    let log: @Sendable (String) -> Void

    private var markers: URL { root.appending(path: "devices", directoryHint: .isDirectory) }
    private var objects: URL { root.appending(path: "objects", directoryHint: .isDirectory) }

    // MARK: - Where the folder is

    func describe() {
        let keys: Set<URLResourceKey> = [
            .isUbiquitousItemKey, .ubiquitousItemContainerDisplayNameKey, .volumeNameKey, .isWritableKey,
        ]
        let values = try? root.resourceValues(forKeys: keys)
        let inICloud = FileManager.default.isUbiquitousItem(at: root)
        log("Folder: \(root.path(percentEncoded: false))")
        log(
            "  isUbiquitousItem=\(inICloud) resource=\(values?.isUbiquitousItem.map(String.init) ?? "nil")"
                + " container=\(values?.ubiquitousItemContainerDisplayName ?? "nil")"
                + " writable=\(values?.isWritable.map(String.init) ?? "nil")")
        if Self.isInsideAppContainer(root) {
            log("  ✗ COPY: the folder is inside an app's container; nothing written here is shared")
        } else if !inICloud {
            log("  ! Not in iCloud Drive as far as the system says")
        }
    }

    /// A picker that copies (LiveContainer's "Fix File Picker") returns a folder inside an app's container, which
    /// can be the host's rather than this app's own.
    static func isInsideAppContainer(_ url: URL) -> Bool {
        let path = url.resolvingSymlinksInPath().path(percentEncoded: false)
        #if os(macOS)
            return path.contains("/Library/Containers/")
        #else
            return path.contains("/Containers/Data/")
        #endif
    }

    // MARK: - Markers

    func writeMarker(_ marker: Marker) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
        let data = try encoder.encode(marker)
        try FileManager.default.createDirectory(at: markers, withIntermediateDirectories: true)
        let file = markers.appending(path: "\(marker.deviceID.uuidString).json")
        try coordinateWrite(file) { try data.write(to: $0, options: .atomic) }
        log("Marker written: generation \(marker.generation), nonce \(marker.nonce.uuidString.prefix(8))")
    }

    /// Fails unless the folder can be listed and holds this device's last marker, read from the folder itself.
    func verifyAccess(expecting own: Marker?) throws {
        let items = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
        guard let own else { return log("Folder listed, \(items.count) items. No marker yet: press Write Marker") }
        let file = markers.appending(path: "\(own.deviceID.uuidString).json")
        try download(file, timeout: 20)
        let read = try JSONDecoder().decode(Marker.self, from: coordinateRead(file) { try Data(contentsOf: $0) })
        guard read.nonce == own.nonce else { throw ProbeError("the folder holds another marker of this device") }
        log("✓ This device's marker was read back after the relaunch. Wait for a new two-way exchange")
    }

    /// Every other device's marker that can be read now.
    func otherMarkers(than own: UUID) throws -> [Marker] {
        guard FileManager.default.fileExists(atPath: markers.path(percentEncoded: false)) else { return [] }
        var found: [Marker] = []
        for file in try files(in: markers) where file.pathExtension == "json" {
            let name = file.deletingPathExtension().lastPathComponent
            guard name != own.uuidString else { continue }
            do {
                try download(file, timeout: 20)
                let marker = try JSONDecoder().decode(
                    Marker.self, from: coordinateRead(file) { try Data(contentsOf: $0) })
                guard marker.deviceID.uuidString == name else { throw ProbeError("the marker names another device") }
                found.append(marker)
            } catch {
                log("  ✗ marker \(name.prefix(8)): \(Self.text(error))")
            }
            let conflicts = NSFileVersion.unresolvedConflictVersionsOfItem(at: file) ?? []
            if !conflicts.isEmpty { log("  ! marker \(name.prefix(8)) has \(conflicts.count) conflict versions") }
        }
        return found
    }

    // MARK: - Objects

    /// Random bytes under the name of their hash, staged outside the shared folder and moved in whole.
    func writeObject(megabytes: Int) throws {
        let staged = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: staged) }
        guard FileManager.default.createFile(atPath: staged.path(percentEncoded: false), contents: nil) else {
            throw ProbeError("cannot create the staged file")
        }
        let handle = try FileHandle(forWritingTo: staged)
        var hasher = SHA256()
        for _ in 0..<megabytes {
            var chunk = Data(count: 1 << 20)
            chunk.withUnsafeMutableBytes { arc4random_buf($0.baseAddress!, $0.count) }
            hasher.update(data: chunk)
            try handle.write(contentsOf: chunk)
        }
        try handle.close()
        let hash = Self.hex(hasher.finalize())
        let shard = objects.appending(path: String(hash.prefix(2)), directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: shard, withIntermediateDirectories: true)
        let start = Date()
        try coordinateWrite(shard.appending(path: hash)) { try FileManager.default.moveItem(at: staged, to: $0) }
        log("Object \(hash.prefix(8)) of \(megabytes) MB moved in, \(Self.seconds(since: start))")
    }

    /// Downloads every object that is not here, reads it and compares its hash with its name.
    func verifyObjects() throws {
        let all = try objectFiles()
        if all.isEmpty { log("No objects in the folder") }
        for file in all {
            let name = file.lastPathComponent
            do {
                log("Object \(name.prefix(8)): \(state(of: file))")
                let start = Date()
                try download(file, timeout: 600)
                let hash = try coordinateRead(file) { try Self.sha256(of: $0) }
                log("  \(hash == name ? "✓ hash matches" : "✗ HASH DIFFERS"), \(Self.seconds(since: start))")
            } catch {
                log("  ✗ \(Self.text(error))")
            }
        }
    }

    /// Removes the local copies of uploaded objects. Never inside a coordinated write (see `evictUbiquitousItem`).
    func evictObjects() throws {
        let all = try objectFiles()
        if all.isEmpty { log("No objects in the folder") }
        for file in all {
            let name = file.lastPathComponent.prefix(8)
            guard values(of: file)?.ubiquitousItemIsUploaded == true else {
                log("Object \(name): not evicted, not uploaded yet — \(state(of: file))")
                continue
            }
            do {
                try FileManager.default.evictUbiquitousItem(at: file)
                log("Object \(name): evicted — \(state(of: file))")
            } catch {
                log("Object \(name): ✗ evict failed: \(Self.text(error))")
            }
        }
    }

    func listStates() throws {
        for directory in [markers, objects]
        where FileManager.default.fileExists(atPath: directory.path(percentEncoded: false)) {
            for file in directory == objects ? try objectFiles() : try files(in: markers) {
                log("\(directory.lastPathComponent)/\(file.lastPathComponent.prefix(8)): \(state(of: file))")
            }
        }
    }

    // MARK: - Files

    private func objectFiles() throws -> [URL] {
        guard FileManager.default.fileExists(atPath: objects.path(percentEncoded: false)) else { return [] }
        return try files(in: objects).filter(\.hasDirectoryPath).flatMap { try files(in: $0) }
            .filter { $0.lastPathComponent.count == 64 }
    }

    /// The directory's items. A file that is not here can be listed as the placeholder `.name.icloud`.
    private func files(in directory: URL) throws -> [URL] {
        try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil).compactMap { url in
            let name = url.lastPathComponent
            guard name.hasPrefix(".") else { return url }
            guard name.hasSuffix(".icloud") else { return nil }
            log("  placeholder file: \(name.prefix(20))…")
            return directory.appending(path: String(name.dropFirst().dropLast(7)))
        }
    }

    private func values(of file: URL) -> URLResourceValues? {
        var fresh = file
        fresh.removeAllCachedResourceValues()
        return try? fresh.resourceValues(forKeys: [
            .isUbiquitousItemKey, .ubiquitousItemDownloadingStatusKey, .ubiquitousItemIsDownloadingKey,
            .ubiquitousItemIsUploadedKey, .ubiquitousItemIsUploadingKey, .ubiquitousItemHasUnresolvedConflictsKey,
            .ubiquitousItemUploadingErrorKey, .ubiquitousItemDownloadingErrorKey, .fileSizeKey,
            .totalFileAllocatedSizeKey,
        ])
    }

    private func state(of file: URL) -> String {
        guard let v = values(of: file) else { return "no resource values" }
        func flag(_ name: String, _ value: Bool?) -> String { "\(name)=\(value.map(String.init) ?? "nil")" }
        var parts = [
            v.ubiquitousItemDownloadingStatus?.rawValue.replacingOccurrences(
                of: "NSURLUbiquitousItemDownloadingStatus", with: "") ?? "no iCloud status",
            flag("uploaded", v.ubiquitousItemIsUploaded), flag("uploading", v.ubiquitousItemIsUploading),
            "size=\(v.fileSize ?? -1)", "onDisk=\(v.totalFileAllocatedSize ?? -1)",
        ]
        if v.ubiquitousItemHasUnresolvedConflicts == true { parts.append("CONFLICT") }
        if let error = v.ubiquitousItemUploadingError { parts.append("upload error: \(Self.text(error))") }
        if let error = v.ubiquitousItemDownloadingError { parts.append("download error: \(Self.text(error))") }
        return parts.joined(separator: " ")
    }

    /// Asks for the current version and waits with a limit: a coordinated read alone would wait without one.
    private func download(_ file: URL, timeout: TimeInterval) throws {
        guard let first = values(of: file), first.isUbiquitousItem == true else { return }
        try FileManager.default.startDownloadingUbiquitousItem(at: file)
        let deadline = Date().addingTimeInterval(timeout)
        while values(of: file)?.ubiquitousItemDownloadingStatus != .current {
            guard Date() < deadline else {
                throw ProbeError("not downloaded in \(Int(timeout)) s — \(state(of: file))")
            }
            Thread.sleep(forTimeInterval: 0.25)
        }
    }

    private func coordinateRead<T>(_ url: URL, _ body: (URL) throws -> T) throws -> T {
        var coordination: NSError?
        var result: Result<T, Error>?
        let coordinator = NSFileCoordinator()
        let limit = Self.cancelIfWaiting(coordinator)
        coordinator.coordinate(readingItemAt: url, error: &coordination) { url in
            limit.cancel()
            result = Result { try body(url) }
        }
        limit.cancel()
        if let coordination { throw coordination }
        guard let result else { throw ProbeError("the coordinated read did not run") }
        return try result.get()
    }

    private func coordinateWrite(_ url: URL, _ body: (URL) throws -> Void) throws {
        var coordination: NSError?
        var result: Result<Void, Error>?
        let coordinator = NSFileCoordinator()
        let limit = Self.cancelIfWaiting(coordinator)
        coordinator.coordinate(writingItemAt: url, options: .forReplacing, error: &coordination) { url in
            limit.cancel()
            result = Result { try body(url) }
        }
        limit.cancel()
        if let coordination { throw coordination }
        guard let result else { throw ProbeError("the coordinated write did not run") }
        try result.get()
    }

    /// Ends the wait for access after a minute. Work that has access is not interrupted.
    private static func cancelIfWaiting(_ coordinator: NSFileCoordinator) -> DispatchWorkItem {
        let item = DispatchWorkItem { coordinator.cancel() }
        DispatchQueue.global().asyncAfter(deadline: .now() + 60, execute: item)
        return item
    }

    // MARK: - Helpers

    private static func sha256(of url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while try autoreleasepool(invoking: {
            guard let data = try handle.read(upToCount: 1 << 20), !data.isEmpty else { return false }
            hasher.update(data: data)
            return true
        }) {}
        return hex(hasher.finalize())
    }

    private static func hex(_ digest: SHA256.Digest) -> String { digest.map { String(format: "%02x", $0) }.joined() }

    private static func seconds(since start: Date) -> String {
        String(format: "%.1f s", Date().timeIntervalSince(start))
    }

    static func text(_ error: Error) -> String {
        let error = error as NSError
        return "\(error.localizedDescription) [\(error.domain) \(error.code)]"
    }
}
