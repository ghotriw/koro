import Foundation
import KoroBindings

/// A folder of iCloud Drive, or any other one, for the core. iCloud moves the files by itself: here they are listed, asked for, copied, put and
/// deleted. Without an entitlement for iCloud, so it works in an app that is signed for free.
nonisolated final class CloudFolder: SyncFolder {
    private let root: URL
    /// Seconds to wait for a file that another process holds.
    private let patience: TimeInterval
    /// The user does not want to wait any more.
    private let isStopped: Flag

    init(_ root: URL, patience: TimeInterval = 30, isStopped: Flag = Flag()) {
        (self.root, self.patience, self.isStopped) = (root, patience, isStopped)
    }

    func list(prefix: String) throws -> [SharedFile] {
        // Without it there is no telling an empty folder from one that is gone.
        guard let top = try? contents(of: root) else { throw FolderProblem.AccessLost }
        var files: [SharedFile] = []
        func add(_ items: [URL], to path: String) throws {
            if items.isEmpty, !path.isEmpty, path.hasPrefix(prefix) { files.append(SharedFile(name: path, size: 0)) }
            for item in items {
                guard !isStopped.isSet else { throw problem(CocoaError(.userCancelled)) }
                let name = path + item.lastPathComponent
                let values: URLResourceValues
                do {
                    values = try item.resourceValues(forKeys: Self.keys)
                } catch CocoaError.fileReadNoSuchFile {
                    // Deleted meanwhile. Anything else must not hide what is there.
                    continue
                } catch {
                    throw FolderProblem.Failed(reason: error.localizedDescription)
                }
                if values.isDirectory == true {
                    // Only where there can be something of it.
                    guard prefix.hasPrefix(name + "/") || (name + "/").hasPrefix(prefix) else { continue }
                    do {
                        try add(contents(of: item), to: name + "/")
                    } catch CocoaError.fileReadNoSuchFile {
                        // Deleted meanwhile.
                    } catch {
                        // Not as if nothing were in it.
                        throw FolderProblem.Failed(reason: error.localizedDescription)
                    }
                } else if name.hasPrefix(prefix) {
                    files.append(SharedFile(name: name, size: UInt64(values.fileSize ?? 0)))
                }
            }
        }
        try add(top, to: "")
        return files.sorted { $0.name < $1.name }
    }

    func copy(name: String, destination: String) throws -> Copied {
        let file = root.appending(path: name)
        guard exists(file) else { return try missing() }
        guard isHere(file) else {
            // Without a network it fails or waits, and either way the file comes later.
            try? FileManager.default.startDownloadingUbiquitousItem(at: file)
            return .coming
        }
        do {
            try coordinate(.reading(file, .withoutChanges)) {
                try FileManager.default.copyItem(at: $0, to: URL(filePath: destination))
            }
            return .here
        } catch let error as CocoaError {
            switch error.code {
            case .fileReadNoSuchFile, .fileNoSuchFile: return try missing()
            // The disk of this device.
            case .fileWriteOutOfSpace, .fileWriteVolumeReadOnly, .fileWriteFileExists:
                throw FolderProblem.Failed(reason: error.localizedDescription)
            // Held by another process, or evicted in this moment.
            default: return .coming
            }
        }
    }

    func put(file: String, name: String) throws {
        let destination = root.appending(path: name)
        // Never the folder itself: one that is gone must not come back empty.
        guard exists(root) else { throw FolderProblem.AccessLost }
        guard !exists(destination) else { return }
        // Moved in whole, which only works on one volume. iCloud would upload what is made in the folder itself, so that is for other disks.
        let isNear = volume(of: root).map { $0.isEqual(volume(of: .temporaryDirectory)) } ?? false
        let staged = (isNear ? URL.temporaryDirectory : root).appending(path: ".sync-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: staged) }
        do {
            try FileManager.default.copyItem(at: URL(filePath: file), to: staged)
        } catch where isNear {
            // The disk of this device, and not iCloud.
            throw FolderProblem.Failed(reason: error.localizedDescription)
        } catch {
            throw problem(error)
        }
        var made: [URL] = []
        do {
            try makeFolders(for: name, made: &made)
            try stoppable {
                try coordinate(.writing(destination, .forReplacing)) { place in
                    // Another device was first: of one name there is one content.
                    guard !exists(place) else { return }
                    try FileManager.default.moveItem(at: staged, to: place)
                }
            }
        } catch {
            // An empty one would look like a library that is still arriving. Nothing is removed that has something in it.
            for folder in made.reversed() { rmdir(folder.path(percentEncoded: false)) }
            throw problem(error)
        }
    }

    /// One in the other, beginning in the folder itself: that one is never made anew, or the files would go where nobody looks for them.
    private func makeFolders(for name: String, made: inout [URL]) throws {
        var folder = root
        for part in name.split(separator: "/").dropLast() {
            folder.append(path: String(part), directoryHint: .isDirectory)
            guard !exists(folder) else { continue }
            do {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
                made.append(folder)
            } catch CocoaError.fileWriteFileExists {
                // Another device was first.
            }
        }
    }

    func delete(name: String) throws {
        let file = root.appending(path: name)
        guard exists(file) else {
            _ = try missing()
            return
        }
        do {
            try stoppable { try coordinate(.writing(file, .forDeleting)) { try FileManager.default.removeItem(at: $0) } }
        } catch CocoaError.fileNoSuchFile {
            // Another device was first.
        } catch {
            throw problem(error)
        }
    }

    func wait(seconds: Double) { Thread.sleep(forTimeInterval: min(seconds, 0.5)) }

    /// Somebody else's file can be beside them.
    static func isObject(_ name: String) -> Bool { name.wholeMatch(of: /objects\/([0-9a-f]{2})\/\1[0-9a-f]{62}/) != nil }

    /// Removes the copies of objects that iCloud has, never the objects. Returns those that are gone, and whether there are others that iCloud
    /// does not have yet. What the devices say stays: it is small, and every sync reads it. Nothing waits for other processes here, as the
    /// system wants it.
    func freeCopies(except kept: Set<String>) -> (Set<String>, areLeft: Bool) {
        var (freed, areLeft) = (Set<String>(), false)
        for file in (try? list(prefix: "objects/")) ?? [] where Self.isObject(file.name) && !kept.contains(file.name) {
            if isStopped.isSet { return (freed, true) }
            var item = root.appending(path: file.name)
            item.removeAllCachedResourceValues()
            let values = try? item.resourceValues(forKeys: [.isUbiquitousItemKey, .ubiquitousItemIsUploadedKey, .ubiquitousItemDownloadingStatusKey])
            guard values?.isUbiquitousItem == true, values?.ubiquitousItemDownloadingStatus != .notDownloaded else { continue }
            if values?.ubiquitousItemIsUploaded != true {
                areLeft = true
            } else if (try? FileManager.default.evictUbiquitousItem(at: item)) != nil {
                freed.insert(file.name)
            }
        }
        return (freed, areLeft)
    }

    // MARK: -

    private static let keys: Set<URLResourceKey> = [.isDirectoryKey, .fileSizeKey]

    private func contents(of folder: URL) throws -> [URL] {
        try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: Array(Self.keys), options: .skipsHiddenFiles)
    }

    private func volume(of folder: URL) -> (any NSObjectProtocol)? {
        (try? folder.resourceValues(forKeys: [.volumeIdentifierKey]))?.volumeIdentifier
    }

    private func exists(_ file: URL) -> Bool { FileManager.default.fileExists(atPath: file.path(percentEncoded: false)) }

    private func missing() throws -> Copied {
        guard exists(root) else { throw FolderProblem.AccessLost }
        return .missing
    }

    /// Whether the contents are on this device. Any version will do, since a file is never given other contents.
    private func isHere(_ file: URL) -> Bool {
        var fresh = file
        fresh.removeAllCachedResourceValues()
        let values = try? fresh.resourceValues(forKeys: [.isUbiquitousItemKey, .ubiquitousItemDownloadingStatusKey])
        return values?.isUbiquitousItem != true || values?.ubiquitousItemDownloadingStatus != .notDownloaded
    }

    private func coordinate<T>(_ access: FileAccess.Access, _ work: (URL) throws -> T) throws -> T {
        let end = Date.now.addingTimeInterval(patience)
        return try FileAccess.coordinate(access, endsWhen: { [isStopped] in Date.now > end || isStopped.isSet }, work)
    }

    /// What is put last tells the others of all the rest, so nothing begins once the user stopped.
    private func stoppable(_ work: () throws -> Void) throws {
        guard !isStopped.isSet else { throw CocoaError(.userCancelled) }
        try work()
    }

    private func problem(_ error: any Error) -> FolderProblem {
        switch error {
        case CocoaError.fileWriteOutOfSpace: .Full
        case CocoaError.userCancelled: .Failed(reason: String(localized: "iCloud Drive is busy. Try again later."))
        default: exists(root) ? .Failed(reason: error.localizedDescription) : .AccessLost
        }
    }
}
