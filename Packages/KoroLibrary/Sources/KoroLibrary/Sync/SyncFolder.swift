import Foundation

nonisolated enum SyncFolderError: LocalizedError, Equatable {
    /// The system no longer lets the app into the folder, or the folder is gone.
    case accessLost
    /// The picker gave a copy of the folder inside an app's container.
    case isCopy
    case alreadyHasLibrary
    /// Other files are in the folder a library should be created in.
    case notEmpty
    /// Files of a library without its `library.json`, which has not arrived yet.
    case libraryNotHereYet
    case severalLibraries
    case otherLibrary
    /// Kept in iCloud and not downloaded in time.
    case notDownloaded(String)
    /// The file is here, and a version in conflict with it cannot be read now.
    case versionNotDownloaded(String)
    /// Another process kept the file for longer than the wait allows.
    case busy(String)
    case missing(String)
    /// This device's own manifest is damaged. Publishing would replace it, and it can be the only one that names records
    /// of a library that was lost, so nothing is synced until the user agrees to that.
    case recordDamaged
    /// Another version of this device's own manifest came during the sync.
    case recordChanged
    /// The contents are not what the name or the format says.
    case damaged(String)

    var errorDescription: String? {
        switch self {
        case .accessLost: "Koro can no longer open the sync folder. Choose it again."
        case .isCopy:
            "Koro was given a copy of the folder instead of the folder. In LiveContainer, turn on “Fix File Picker” "
                + "and turn off “(Legacy) Fix File Picker” in the settings of Koro, then choose the folder again."
        case .alreadyHasLibrary: "This folder already holds a Koro library. Connect to it instead."
        case .notEmpty: "This folder holds other files. Create an empty folder for Koro and choose that."
        case .libraryNotHereYet: "The library in this folder has not finished arriving from iCloud. Try again later."
        case .severalLibraries:
            "Two devices created a library in this folder at the same time. Keep one “library.json” in it."
        case .otherLibrary: "This folder holds another Koro library than the one this device syncs with."
        case .notDownloaded(let name): "“\(name)” has not been downloaded from iCloud yet."
        case .versionNotDownloaded(let name): "Another version of “\(name)” has not been downloaded from iCloud yet."
        case .busy(let name): "“\(name)” is in use. Try again later."
        case .missing(let name): "“\(name)” is not in the sync folder."
        case .recordDamaged: "This device’s record in the sync folder is damaged. Nothing was synced."
        case .recordChanged: "iCloud brought another version of this device’s record during the sync. Try again later."
        case .damaged(let name): "“\(name)” in the sync folder is damaged."
        }
    }
}

/// The folder of iCloud Drive devices sync through, chosen by the user (see docs/icloud-sync.md):
///
///     library.json             the library's id
///     devices/<device ID>.json what each device says about its library; one writer each
///     objects/ab/<SHA-256>     texts, documents, audio, timings, images: immutable, named by their hash
///
/// Every access is coordinated with the system's sync and bounded in time. Nothing here touches the store, and
/// nothing deletes an object.
public nonisolated struct SyncFolder: Sendable {
    let root: URL
    /// How long to wait for a file another process holds.
    var accessTimeout: Duration = .seconds(60)
    /// How long to wait for `library.json` and the manifests. Objects have a wait of their own.
    var downloadTimeout: Duration = .seconds(30)
    /// Whether a file's contents are on this device. Tests replace it.
    var isLocal: @Sendable (URL) -> Bool = {
        guard let values = Self.values(of: $0, [.isUbiquitousItemKey, .ubiquitousItemDownloadingStatusKey]),
            values.isUbiquitousItem == true
        else { return true }
        return values.ubiquitousItemDownloadingStatus == .current
    }

    /// Removes a file's local copy. Tests replace it.
    var evict: @Sendable (URL) -> Eviction = { Self.evict($0) }

    /// The versions of a file that conflict with the current one. Tests replace it.
    var conflicts: @Sendable (URL) -> [Version] = {
        (NSFileVersion.unresolvedConflictVersionsOfItem(at: $0) ?? [])
            .map { Version(url: $0.url, isLocal: $0.hasLocalContents) }
    }

    struct Version: Sendable {
        let url: URL
        /// One that is not may be read only in a coordinated read, which downloads it.
        let isLocal: Bool
    }

    private var libraryFile: URL { root.appending(path: "library.json", directoryHint: .notDirectory) }
    private var devices: URL { root.appending(path: "devices", directoryHint: .isDirectory) }
    private var objects: URL { root.appending(path: "objects", directoryHint: .isDirectory) }

    private func deviceFile(_ id: UUID) -> URL {
        devices.appending(path: "\(id.uuidString).json", directoryHint: .notDirectory)
    }

    // MARK: - Library

    /// The library in the folder, or nil when the folder has none. Files of a library without `library.json` are an
    /// error, not an empty folder: it is still on its way. So is a folder with anything else in it, which is the user's own.
    @concurrent
    func library() async throws -> SyncLibrary? {
        let names = try contents(of: root).map(\.lastPathComponent)
        // iCloud keeps both files when two devices create one of the same name.
        let copies = names.filter { $0.hasPrefix("library") && $0.hasSuffix(".json") }
        guard copies.count <= 1 else { throw SyncFolderError.severalLibraries }
        guard names.contains("library.json") else {
            guard copies.isEmpty else { throw SyncFolderError.severalLibraries }
            guard !names.contains("devices"), !names.contains("objects") else {
                throw SyncFolderError.libraryNotHereYet
            }
            // Finder's own files, such as .DS_Store, are hidden.
            guard names.allSatisfy({ $0.hasPrefix(".") }) else { throw SyncFolderError.notEmpty }
            return nil
        }
        let data = try await read(libraryFile)
        guard NSFileVersion.unresolvedConflictVersionsOfItem(at: libraryFile)?.isEmpty ?? true else {
            throw SyncFolderError.severalLibraries
        }
        do {
            return try JSONDecoder().decode(SyncLibrary.self, from: data)
        } catch {
            throw SyncFolderError.damaged("library.json")
        }
    }

    /// Makes the folder a new library, only when the user asks for one: a device never does it on its own, since the
    /// existing library may not have arrived yet.
    @concurrent
    func createLibrary() async throws -> SyncLibrary {
        guard try await library() == nil else { throw SyncFolderError.alreadyHasLibrary }
        let library = SyncLibrary(libraryID: UUID(), createdAt: .now)
        let data = try JSONEncoder().encode(library)
        try await coordinate(.writingIntent(with: libraryFile)) { url in
            do {
                try data.write(to: url, options: .withoutOverwriting)
            } catch CocoaError.fileWriteFileExists {
                throw SyncFolderError.alreadyHasLibrary
            }
        }
        return library
    }

    // MARK: - Manifests

    struct Manifests {
        var devices: [DeviceManifest] = []
        /// Devices whose manifest, or a version in conflict with it, is in iCloud and could not be downloaded now.
        var waiting: [UUID] = []
    }

    /// The manifests of every device but `ownID`. One of another version, another library, or that cannot be read as a
    /// manifest refuses them all, before anything of any of them is used.
    @concurrent
    func manifests(of libraryID: UUID, except ownID: UUID) async throws -> Manifests {
        var result = Manifests()
        var found: [(name: String, header: DeviceManifest.Header, data: Data)] = []
        for id in try deviceIDs() where id != ownID {
            do {
                let (data, isWhole) = try await newestManifest(of: id)
                guard isWhole else {
                    result.waiting.append(id)
                    continue
                }
                found.append(("\(id.uuidString).json", try header(of: data, device: id, libraryID: libraryID), data))
            } catch let error as SyncFolderError {
                switch error {
                case .notDownloaded, .busy, .missing: result.waiting.append(id)
                default: throw error
                }
            }
        }
        for item in found {
            if let mismatch = item.header.versionMismatch { throw mismatch }
        }
        for item in found {
            guard let manifest = DeviceManifest.decoded(from: item.data) else {
                throw SyncFolderError.damaged(item.name)
            }
            result.devices.append(manifest)
        }
        return result
    }

    /// The devices with a manifest in the folder, whatever it says, but `ownID`. Nil when the folder cannot be read now.
    @concurrent
    func otherDevices(than ownID: UUID) async -> [UUID]? {
        try? deviceIDs().filter { $0 != ownID }
    }

    /// Whether the device's manifest is here and no sync can take it: damaged, or of another version or library.
    @concurrent
    func isUnusable(manifestOf id: UUID, libraryID: UUID) async throws -> Bool {
        guard try deviceIDs().contains(id) else { return false }
        do {
            let data = try await newestManifest(of: id).data
            return try header(of: data, device: id, libraryID: libraryID).versionMismatch != nil
                || DeviceManifest.decoded(from: data) == nil
        } catch SyncFolderError.damaged, SyncFolderError.otherLibrary {
            return true
        } catch SyncFolderError.notDownloaded, SyncFolderError.busy, SyncFolderError.missing {
            return false
        }
    }

    /// The state of the other devices' manifests: another one means that some device published. Nothing is downloaded.
    /// The Mac can know of a newer version for minutes and keep the old date and size until somebody reads the file: all
    /// that tells is that the contents here are not current.
    struct Stamp: Equatable, Sendable {
        fileprivate var files: [String: String] = [:]

        mutating func remove(_ id: UUID) { files[id.uuidString] = nil }
    }

    /// Nil when the folder cannot be read now.
    @concurrent
    func stamp(except ownID: UUID) async -> Stamp? {
        guard let ids = try? deviceIDs() else { return nil }
        var stamp = Stamp()
        for id in ids where id != ownID {
            let values = Self.values(of: deviceFile(id), [.contentModificationDateKey, .fileSizeKey])
            let date = values?.contentModificationDate?.timeIntervalSinceReferenceDate ?? 0
            let isCurrent = isLocal(deviceFile(id))
            stamp.files[id.uuidString] = "\(date) \(values?.fileSize ?? 0)\(isCurrent ? "" : " not here")"
        }
        return stamp
    }

    /// What this device published last, or nil when it has published nothing.
    /// - Parameter lastGeneration: the last one this device knows it published, 0 when it does not know.
    /// - Parameter goesWithout: takes what can be read when a version in conflict cannot.
    /// - Throws: also when the file is there and cannot be read now: it must not be taken for none. The same for a version
    ///   in conflict (`versionNotDownloaded`), unless what was read is the last one published. One of another version
    ///   of the format refuses the sync like any other, and a damaged one (`recordDamaged`) unless `replacesDamaged`, the
    ///   user's word that it may be replaced.
    @concurrent
    func manifest(
        of deviceID: UUID, libraryID: UUID, lastGeneration: UInt64 = 0, goesWithout: Bool = false,
        replacesDamaged: Bool = false
    ) async throws -> DeviceManifest? {
        guard try deviceIDs().contains(deviceID) else { return nil }
        let (data, isWhole) = try await newestManifest(of: deviceID)
        if !isWhole, !goesWithout { try requireLast(data, of: deviceID, lastGeneration: lastGeneration) }
        do {
            return try ownManifest(from: data, of: deviceID, libraryID: libraryID)
        } catch SyncFolderError.recordDamaged where replacesDamaged {
            return nil
        }
    }

    /// A version that cannot be read may be newer than `data`, unless that is the last this device published.
    private func requireLast(_ data: Data, of deviceID: UUID, lastGeneration: UInt64) throws {
        let generation = (try? DeviceManifest.header(of: data))?.generation ?? 0
        guard lastGeneration > 0, generation >= lastGeneration else {
            throw SyncFolderError.versionNotDownloaded("\(deviceID.uuidString).json")
        }
    }

    private func ownManifest(from data: Data, of deviceID: UUID, libraryID: UUID) throws -> DeviceManifest {
        guard let header = try? DeviceManifest.header(of: data) else { throw SyncFolderError.recordDamaged }
        if let mismatch = header.versionMismatch { throw mismatch }
        guard header.libraryID == libraryID, header.deviceID == deviceID,
            let manifest = DeviceManifest.decoded(from: data)
        else { throw SyncFolderError.recordDamaged }
        return manifest
    }

    /// What a sync found of this device's own manifest at its start.
    struct Basis: Sendable {
        /// Nil when there was none, or a damaged one.
        var header: DeviceManifest.Header?
        /// As in `manifest(of:)`.
        var goesWithout = false
    }

    /// Publishes this device's manifest unless the folder already has one that says the same, and returns the
    /// generation there now. Every object the manifest names must be in the folder first.
    /// - Parameters:
    ///   - lastGeneration: the last one this device published, in case its file was lost.
    ///   - replacesDamaged: as in `manifest(of:)`. Without it a damaged one is not replaced.
    ///   - basis: what the merge took this device's own manifest for. iCloud can bring another one while the merge runs or
    ///     files are put: it is not replaced unread (`recordChanged`). Nil to replace any.
    @concurrent
    func publish(
        _ manifest: SyncManifest, damagedObjects: Set<String> = [], libraryID: UUID, deviceID: UUID, deviceName: String,
        lastGeneration: UInt64 = 0, replacesDamaged: Bool = false, basis: Basis? = nil
    ) async throws -> UInt64 {
        // The folder may have been emptied, or replaced by another library's, since it was connected.
        guard let library = try await library() else { throw SyncFolderError.missing("library.json") }
        guard library.libraryID == libraryID else { throw SyncFolderError.otherLibrary }
        let file = deviceFile(deviceID)
        // Also when the file the sync began with is gone since.
        var generation = max(lastGeneration, basis?.header?.generation ?? 0)
        // The file's bytes as they were read, and how many versions were in conflict with it.
        var seen: (data: Data?, conflicts: Int) = (nil, 0)
        if try deviceIDs().contains(deviceID) {
            seen = (try await read(file), conflicts(file).count)
            let (data, isWhole) = try await newestManifest(of: deviceID)
            if !isWhole, let basis, !basis.goesWithout {
                try requireLast(data, of: deviceID, lastGeneration: lastGeneration)
            }
            let published: DeviceManifest?
            do {
                published = try ownManifest(from: data, of: deviceID, libraryID: libraryID)
            } catch SyncFolderError.recordDamaged where replacesDamaged {
                syncLog(.warning, "SyncFolder: this device's damaged manifest is replaced, as the user asked")
                published = nil
            }
            if let basis, basis.header != published?.header { throw SyncFolderError.recordChanged }
            if let header = try? DeviceManifest.header(of: data), header.hasPlausibleGeneration {
                generation = max(generation, header.generation)
                // Written again although it says the same: over versions in conflict, since other devices may have only the
                // older one, and over a file iCloud rolled back, so that no generation is used twice.
                if header.generation >= lastGeneration,
                    conflicts(file).isEmpty, header.deviceName == deviceName, let published,
                    published.damagedObjects == damagedObjects.sorted(),
                    try published.manifest.hasSameContent(as: manifest)
                {
                    return header.generation
                }
            }
        }
        generation += 1
        let data = try DeviceManifest(
            header: .init(
                libraryID: libraryID, deviceID: deviceID, deviceName: deviceName, generation: generation,
                publishedAt: .now),
            manifest: manifest.canonical, damagedObjects: damagedObjects.sorted()
        ).encoded()
        try FileManager.default.createDirectory(at: devices, withIntermediateDirectories: true)
        let (before, isChecked) = (seen, basis != nil)
        try await coordinate(.writingIntent(with: file, options: .forReplacing)) { url in
            // Once more, now that iCloud waits for this access. A file that is gone is no reason not to write one.
            if isChecked, FileManager.default.fileExists(atPath: url.path) {
                guard isLocal(url), try Data(contentsOf: url) == before.data, conflicts(url).count <= before.conflicts
                else { throw SyncFolderError.recordChanged }
            }
            try data.write(to: url, options: .atomic)
            // Versions left by a conflict are this device's own: each says what its library was before, readable or not.
            for version in NSFileVersion.unresolvedConflictVersionsOfItem(at: url) ?? [] {
                version.isResolved = true
                try? version.remove()
            }
        }
        return generation
    }

    /// Takes a device out of the library. If it comes back, it publishes again.
    @concurrent
    func removeManifest(of deviceID: UUID) async throws {
        guard try deviceIDs().contains(deviceID) else { return }
        try await coordinate(.writingIntent(with: deviceFile(deviceID), options: .forDeleting)) {
            try FileManager.default.removeItem(at: $0)
        }
    }

    /// Files named by a device's id. Others, such as a copy iCloud renamed, are nobody's manifest.
    private func deviceIDs() throws -> [UUID] {
        guard try contents(of: root).contains(where: { $0.lastPathComponent == "devices" }) else { return [] }
        return try contents(of: devices).compactMap { url in
            guard url.pathExtension == "json" else { return nil }
            let name = url.deletingPathExtension().lastPathComponent
            guard let id = UUID(uuidString: name), id.uuidString == name else { return nil }
            return id
        }.sorted { $0.uuidString < $1.uuidString }
    }

    /// The manifest's bytes; of conflicting versions, those of the highest generation. Not whole when one of the versions
    /// cannot be read now: it can be a newer one.
    private func newestManifest(of id: UUID) async throws -> (data: Data, isWhole: Bool) {
        let file = deviceFile(id)
        var versions = [try await read(file)]
        var isWhole = true
        for version in conflicts(file) {
            if version.isLocal, let data = try? Data(contentsOf: version.url) {
                versions.append(data)
                continue
            }
            var folder = self
            folder.accessTimeout = downloadTimeout
            do {
                versions.append(
                    try await folder.coordinate(.readingIntent(with: version.url)) { try Data(contentsOf: $0) })
            } catch {
                try Task.checkCancellation()
                syncLog(.warning, "SyncFolder: a version of \(id)'s manifest cannot be read now: \(error)")
                isWhole = false
            }
        }
        return (Self.newest(of: versions), isWhole)
    }

    /// The first of `versions` unless another one is of a higher generation.
    static func newest(of versions: [Data]) -> Data {
        var best = versions[0]
        var generation = (try? DeviceManifest.header(of: best))?.generation
        for data in versions.dropFirst() {
            guard let other = (try? DeviceManifest.header(of: data))?.generation, other > generation ?? 0 else {
                continue
            }
            (best, generation) = (data, other)
        }
        return best
    }

    private func header(of data: Data, device id: UUID, libraryID: UUID) throws -> DeviceManifest.Header {
        guard let header = try? DeviceManifest.header(of: data), header.deviceID == id else {
            throw SyncFolderError.damaged("\(id.uuidString).json")
        }
        guard header.libraryID == libraryID else { throw SyncFolderError.otherLibrary }
        return header
    }

    // MARK: - Objects

    private func objectFile(_ hash: String) throws -> URL {
        // The name comes from another device's manifest: it must not lead out of the folder.
        guard hash.utf8.count == 64, hash.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
            throw SyncFolderError.damaged(String(hash.prefix(80)))
        }
        return objects.appending(path: String(hash.prefix(2)), directoryHint: .isDirectory)
            .appending(path: hash, directoryHint: .notDirectory)
    }

    /// Whether the folder has the object, downloaded or not.
    func hasObject(_ hash: String) throws -> Bool {
        FileManager.default.fileExists(atPath: try objectFile(hash).path)
    }

    /// Those of `hashes` that are not in the folder, downloaded or not.
    @concurrent
    func missingObjects(among hashes: Set<String>) async throws -> Set<String> {
        try hashes.filter { try !hasObject($0) }
    }

    /// Puts the contents of `file` in the folder under `hash`. Returns false when the object is there already. A
    /// downloaded copy is read to see that it is whole, and a damaged one is replaced: to skip objects cheaply, ask
    /// `hasObject` first. One that another device found damaged (`isSuspect`) is downloaded for that. The file may change meanwhile: what is published is a snapshot, and only if it has that hash.
    @concurrent
    @discardableResult
    func putObject(_ hash: String, from file: URL, isSuspect: Bool = false) async throws -> Bool {
        let staged = FileManager.default.temporaryDirectory.appending(path: "sync-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: staged) }
        let destination = try objectFile(hash)
        if isSuspect { try await downloadForCheck(destination) }
        if let size = Self.size(of: file), Self.holds(hash, size: size, at: destination) { return false }
        do {
            try FileSnapshot.make(of: file, at: staged)
        } catch {
            try FileManager.default.copyItem(at: file, to: staged)
        }
        return try await publish(staged, as: hash, at: destination)
    }

    @concurrent
    @discardableResult
    func putObject(_ hash: String, data: Data, isSuspect: Bool = false) async throws -> Bool {
        let staged = FileManager.default.temporaryDirectory.appending(path: "sync-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: staged) }
        let destination = try objectFile(hash)
        if isSuspect { try await downloadForCheck(destination) }
        if Self.holds(hash, size: data.count, at: destination) { return false }
        try data.write(to: staged)
        return try await publish(staged, as: hash, at: destination)
    }

    /// One that cannot be downloaded now is checked by a later run.
    private func downloadForCheck(_ file: URL) async throws {
        do {
            try await download(file, timeout: downloadTimeout)
        } catch is SyncFolderError {}
    }

    private func publish(_ staged: URL, as hash: String, at destination: URL) async throws -> Bool {
        guard try FileHashing.sha256(url: staged) == hash else { throw SyncFolderError.damaged(hash) }
        guard let size = Self.size(of: staged) else { throw SyncFolderError.missing(hash) }
        try FileManager.default.createDirectory(
            at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        return try await coordinate(.writingIntent(with: destination, options: .forReplacing)) { url in
            if FileManager.default.fileExists(atPath: url.path) {
                // Another device's copy may have arrived meanwhile.
                if Self.holds(hash, size: size, at: url) { return false }
                _ = try FileManager.default.replaceItemAt(url, withItemAt: staged)
            } else {
                try FileManager.default.moveItem(at: staged, to: url)
            }
            return true
        }
    }

    /// Asks iCloud for objects that are not on this device, without waiting for them.
    @concurrent
    func requestObjects(_ hashes: [String]) async {
        for hash in hashes {
            guard let file = try? objectFile(hash), FileManager.default.fileExists(atPath: file.path), !isLocal(file)
            else { continue }
            try? FileManager.default.startDownloadingUbiquitousItem(at: file)
        }
    }

    /// The first of the objects that need not be waited for: on this device, or not in the folder at all.
    @concurrent
    func firstSettled(of hashes: [String]) async -> String? {
        hashes.first { hash in
            guard let file = try? objectFile(hash) else { return true }
            return !FileManager.default.fileExists(atPath: file.path) || isLocal(file)
        }
    }

    /// Downloads the object if needed and copies it to `destination`, which must not exist. Nothing is left there
    /// unless the copy has the object's hash.
    @concurrent
    func fetchObject(_ hash: String, to destination: URL, timeout: Duration = .seconds(600)) async throws {
        let file = try objectFile(hash)
        try await download(file, timeout: timeout)
        do {
            try await reading(file) { try FileManager.default.copyItem(at: $0, to: destination) }
            guard try FileHashing.sha256(url: destination) == hash else { throw SyncFolderError.damaged(hash) }
        } catch {
            try? FileManager.default.removeItem(at: destination)
            throw error
        }
    }

    // MARK: - Space

    public struct Usage: Equatable, Sendable {
        /// Of all objects: what they take in iCloud.
        public var total: Int64 = 0
        /// Of the copies on this device.
        public var local: Int64 = 0
    }

    /// Nil when the folder cannot be read now.
    @concurrent
    func usage() async -> Usage? {
        guard let files = try? objectFiles() else { return nil }
        var usage = Usage()
        for file in files {
            if Task.isCancelled { return nil }
            let values = Self.values(of: file, [.fileSizeKey, .totalFileAllocatedSizeKey])
            usage.total += Int64(values?.fileSize ?? 0)
            if isLocal(file) { usage.local += Int64(values?.totalFileAllocatedSize ?? 0) }
        }
        return usage
    }

    struct Freed: Sendable {
        var hashes: Set<String> = []
        /// Copies that iCloud does not have yet, so they stay.
        var notUploaded = 0
    }

    /// Removes the local copies of objects, never the objects: what the library took from them or put in them it has
    /// itself. A copy that cannot be removed, such as in a folder kept downloaded, stays.
    @concurrent
    func freeLocalCopies(except kept: Set<String>) async -> Freed {
        var freed = Freed()
        for file in (try? objectFiles()) ?? [] {
            if Task.isCancelled { break }
            let hash = file.lastPathComponent
            guard !kept.contains(hash), isLocal(file) else { continue }
            switch evict(file) {
            case .evicted: freed.hashes.insert(hash)
            case .notUploaded: freed.notUploaded += 1
            case .refused: break
            }
        }
        return freed
    }

    /// Every object in the folder with its size, downloaded or not.
    @concurrent
    func objects() async throws -> [String: Int64] {
        var sizes: [String: Int64] = [:]
        for file in try objectFiles() { sizes[file.lastPathComponent] = Int64(Self.size(of: file) ?? 0) }
        return sizes
    }

    /// Deletes objects for good, in iCloud and on every device. Returns those that are gone.
    @concurrent
    func deleteObjects(_ hashes: Set<String>) async -> Set<String> {
        var deleted: Set<String> = []
        for hash in hashes {
            guard !Task.isCancelled, let file = try? objectFile(hash) else { break }
            do {
                try await coordinate(.writingIntent(with: file, options: .forDeleting)) {
                    try FileManager.default.removeItem(at: $0)
                }
                deleted.insert(hash)
            } catch CocoaError.fileNoSuchFile {
                // Another device was first.
                deleted.insert(hash)
            } catch {
                syncLog(.warning, "SyncFolder: could not delete object \(hash.prefix(8)): \(error)")
            }
        }
        return deleted
    }

    enum Eviction: Sendable { case evicted, notUploaded, refused }

    /// Not coordinated: see `FileManager.evictUbiquitousItem(at:)`.
    private static func evict(_ file: URL) -> Eviction {
        let values = values(of: file, [.isUbiquitousItemKey, .ubiquitousItemIsUploadedKey])
        guard values?.isUbiquitousItem == true else { return .refused }
        guard values?.ubiquitousItemIsUploaded == true else { return .notUploaded }
        return (try? FileManager.default.evictUbiquitousItem(at: file)) == nil ? .refused : .evicted
    }

    /// Every object in the folder, downloaded or not.
    private func objectFiles() throws -> [URL] {
        guard try contents(of: root).contains(where: { $0.lastPathComponent == "objects" }) else { return [] }
        return try contents(of: objects).filter { $0.lastPathComponent.utf8.count == 2 }
            .flatMap { (try? contents(of: $0)) ?? [] }
            .filter { (try? objectFile($0.lastPathComponent)) != nil }
    }

    // MARK: - Files

    private func contents(of directory: URL) throws -> [URL] {
        do {
            return try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        } catch {
            throw SyncFolderError.accessLost
        }
    }

    private static func values(of file: URL, _ keys: Set<URLResourceKey>) -> URLResourceValues? {
        var fresh = file
        fresh.removeAllCachedResourceValues()
        return try? fresh.resourceValues(forKeys: keys)
    }

    /// The full size, also of a file that is not downloaded.
    private static func size(of file: URL) -> Int? { values(of: file, [.fileSizeKey])?.fileSize }

    /// Whether `file` is the object. One that is not downloaded is judged by its size alone: reading it would fetch it.
    private static func holds(_ hash: String, size: Int, at file: URL) -> Bool {
        guard let values = values(of: file, [.fileSizeKey, .isUbiquitousItemKey, .ubiquitousItemDownloadingStatusKey]),
            values.fileSize == size
        else { return false }
        if values.isUbiquitousItem == true, values.ubiquitousItemDownloadingStatus == .notDownloaded { return true }
        return (try? FileHashing.sha256(url: file)) == hash
    }

    private func read(_ file: URL) async throws -> Data {
        try await download(file, timeout: downloadTimeout)
        return try await reading(file) { try Data(contentsOf: $0) }
    }

    /// A coordinated read. That iCloud cannot give the file now is about this file only, unlike a failure to write the
    /// copy here: the first becomes `missing` or `notDownloaded`, the second is thrown as it is.
    /// A copy whose source cannot be read fails with a code for writing too, so only what is surely local counts as such.
    private func reading<T: Sendable>(_ file: URL, _ body: @escaping @Sendable (URL) throws -> T) async throws -> T {
        do {
            return try await coordinate(.readingIntent(with: file), body)
        } catch let error as CocoaError {
            switch error.code {
            case .fileReadNoSuchFile, .fileNoSuchFile:
                throw SyncFolderError.missing(file.lastPathComponent)
            case .fileWriteOutOfSpace, .fileWriteVolumeReadOnly, .fileWriteFileExists:
                throw error
            default:
                throw SyncFolderError.notDownloaded(file.lastPathComponent)
            }
        }
    }

    /// Asks iCloud for the current version and waits for it: a coordinated read alone waits without a limit when the
    /// device is offline.
    private func download(_ file: URL, timeout: Duration) async throws {
        let name = file.lastPathComponent
        guard FileManager.default.fileExists(atPath: file.path) else { throw SyncFolderError.missing(name) }
        guard !isLocal(file) else { return }
        do {
            try FileManager.default.startDownloadingUbiquitousItem(at: file)
        } catch {
            throw SyncFolderError.notDownloaded(name)
        }
        let deadline = ContinuousClock.now + timeout
        while !isLocal(file) {
            guard ContinuousClock.now < deadline else { throw SyncFolderError.notDownloaded(name) }
            try await Task.sleep(for: .milliseconds(250))
        }
    }

    /// Runs `body` once the system grants the access, off the calling thread. The wait ends after `accessTimeout` or
    /// when the task is cancelled; work that has its access is not interrupted.
    private func coordinate<T: Sendable>(
        _ intent: NSFileAccessIntent, _ body: @escaping @Sendable (URL) throws -> T
    ) async throws -> T {
        let name = intent.url.lastPathComponent
        let access = Access(intent)
        try Task.checkCancellation()
        let limit = Task {
            try await Task.sleep(for: accessTimeout)
            access.coordinator.cancel()
        }
        defer { limit.cancel() }
        do {
            return try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    access.coordinator.coordinate(with: [access.intent], queue: access.queue) { error in
                        limit.cancel()
                        continuation.resume(
                            with: Result {
                                if let error { throw error }
                                // The file may have moved while waiting: the intent has its place now.
                                return try body(access.intent.url)
                            })
                    }
                }
            } onCancel: {
                access.coordinator.cancel()
            }
        } catch CocoaError.userCancelled {
            try Task.checkCancellation()
            throw SyncFolderError.busy(name)
        }
    }

    /// One coordinated access. `cancel()` may be called from any thread; the rest is used by one access only.
    private final class Access: @unchecked Sendable {
        let coordinator = NSFileCoordinator()
        let queue = OperationQueue()
        let intent: NSFileAccessIntent

        init(_ intent: NSFileAccessIntent) { self.intent = intent }
    }
}
