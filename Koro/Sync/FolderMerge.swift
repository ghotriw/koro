import Foundation
import SwiftData

/// Brings into the library what other devices published in the sync folder. What a merge waits for is taken from the
/// folder's objects. What is not there yet is left for the next run, which works it out again: nothing is remembered
/// between runs, so one may end at any point.
@MainActor
struct FolderMerge {
    let folder: SyncFolder
    let context: ModelContext
    var books = BookStorage()
    var timeout: Duration = .seconds(60)
    var audioTimeout: Duration = .seconds(600)
    /// Whether audio missing here is fetched. Audio that replaces other audio is part of its entry and always is.
    var fetchesMissingAudio = true

    /// Objects that could not be had, by hash.
    typealias Missing = [String: SyncFolderError]

    /// Every device's texts come first, then audio, which can take much longer.
    /// - Throws: when the library cannot be read or saved, the folder's access is lost, or the task is cancelled.
    ///   What was applied until then stays.
    @discardableResult
    func run(_ devices: [DeviceManifest]) async throws -> Missing {
        try await SyncEngine.separately(books: books) { try await merge(devices) }
    }

    private func merge(_ devices: [DeviceManifest]) async throws -> Missing {
        var missing: Missing = [:]
        for device in devices {
            try Task.checkCancellation()
            try SyncEngine.merge(published: device.manifest, by: device.header.deviceID, context: context)
            try await fetch(from: device.header.deviceID, &missing)
        }
        guard fetchesMissingAudio else { return missing }
        for device in devices {
            try Task.checkCancellation()
            let id = device.header.deviceID
            try SyncEngine.awaitMissingAudio(in: device.manifest, from: id, context: context)
            try await fetch(from: id, &missing)
        }
        return missing
    }

    private func fetch(from device: UUID, _ missing: inout Missing) async throws {
        defer { SyncEngine.discard(from: device) }
        var asked: Set<SyncEngine.Need> = []
        // Asked again after each: a book's data names its resources, and a dropped entry needs nothing more.
        while let need = SyncEngine.needs(from: device).first(where: { !asked.contains($0) }) {
            try Task.checkCancellation()
            asked.insert(need)
            let file = FileManager.default.temporaryDirectory.appending(path: "sync-\(UUID().uuidString)")
            do {
                if need.hash == FileHashing.emptyHash {
                    try Data().write(to: file)
                } else if let error = missing[need.hash] {
                    throw error
                } else {
                    try await folder.fetchObject(need.hash, to: file, timeout: need.isAudio ? audioTimeout : timeout)
                }
                SyncEngine.handleReceivedResource(
                    name: need.name, at: file, fromPeerUUID: device, context: context, manager: nil)
            } catch let error as SyncFolderError {
                if error == .accessLost { throw error }
                // Not counted when nothing is on its way.
                if need.isShared || error != .missing(need.hash) { missing[need.hash] = error }
                SyncEngine.resourceUnavailable(need.name, from: device, context: context, manager: nil)
            }
            try SyncEngine.throwFailure()
        }
    }
}
