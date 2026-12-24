import Foundation
import KoroLibrary
import SwiftData

/// Brings into the library what other devices published in the sync folder. What a merge waits for is taken from the
/// folder's objects. What is not there yet is left for the next run, which works it out again: nothing is remembered
/// between runs, so one may end at any point.
@MainActor
struct FolderMerge {
    let folder: SyncFolder
    let context: ModelContext
    let itemsInUse: ItemsInUse
    var books = BookStorage()
    /// How long to wait when nothing arrives any more. What iCloud goes on downloading is taken by the next run.
    var timeout: Duration = .seconds(60)
    var audioTimeout: Duration = .seconds(120)
    /// Whether audio missing here is fetched. Audio that replaces other audio is part of its entry and always is.
    var fetchesMissingAudio = true
    /// Where objects are copied until the library takes them. Nothing stays there after a run, however it ends.
    var downloads = FileManager.default.temporaryDirectory

    var hooks = SyncEngine.Hooks()

    /// Objects that could not be had, by hash.
    typealias Missing = [String: SyncFolderError]

    /// Every device's texts come first, then audio, which can take much longer.
    /// - Throws: when the library cannot be read or saved, the folder's access is lost, or the task is cancelled.
    ///   What was applied until then stays.
    @discardableResult
    func run(_ devices: [DeviceManifest]) async throws -> Missing {
        // What this run stages is its own: anything else may run while it waits for downloads.
        let engine = SyncEngine(context: context, books: books, itemsInUse: itemsInUse, hooks: hooks)
        defer { engine.discardAll() }
        var missing: Missing = [:]
        for device in devices {
            try Task.checkCancellation()
            try engine.merge(published: device.manifest, by: device.header.deviceID)
            try await fetch(for: engine, from: device.header.deviceID, &missing)
        }
        guard fetchesMissingAudio else { return missing }
        for device in devices {
            try Task.checkCancellation()
            let id = device.header.deviceID
            try engine.awaitMissingAudio(in: device.manifest, from: id)
            try await fetch(for: engine, from: id, &missing)
        }
        return missing
    }

    /// Everything is asked for at once and taken as it arrives, so one object that does not come holds up nothing else,
    /// and without a network the wait is one timeout.
    private func fetch(for engine: SyncEngine, from device: UUID, _ missing: inout Missing) async throws {
        defer { engine.discard(from: device) }
        var taken: Set<SyncEngine.Need> = []
        var requested: Set<String> = []
        var lastProgress = ContinuousClock.now
        while true {
            try Task.checkCancellation()
            // Worked out again after each: a book's data names its resources, and a dropped entry needs nothing more.
            let needs = engine.needs(from: device).filter { !taken.contains($0) }
            guard !needs.isEmpty else { return }
            let new = needs.map(\.hash).filter { requested.insert($0).inserted }
            if !new.isEmpty {
                await folder.requestObjects(new.filter { missing[$0] == nil })
                lastProgress = .now
            }
            let need: SyncEngine.Need
            if let known = needs.first(where: { $0.hash == FileHashing.emptyHash || missing[$0.hash] != nil }) {
                need = known
            } else if let hash = await folder.firstSettled(of: needs.map(\.hash)),
                let settled = needs.first(where: { $0.hash == hash })
            {
                need = settled
            } else if ContinuousClock.now - lastProgress
                < (needs.contains(where: \.resource.isAudio) ? audioTimeout : timeout)
            {
                try await Task.sleep(for: .milliseconds(250))
                continue
            } else {
                need = needs[0]
            }
            taken.insert(need)
            if try await take(need, for: engine, from: device, &missing) { lastProgress = .now }
        }
    }

    /// Gives the object to the merge, or tells it to go on without. Returns whether it was there.
    private func take(
        _ need: SyncEngine.Need, for engine: SyncEngine, from device: UUID, _ missing: inout Missing
    ) async throws -> Bool {
        let file = downloads.appending(path: "sync-\(UUID().uuidString)")
        do {
            if need.hash == FileHashing.emptyHash {
                try Data().write(to: file)
            } else if let error = missing[need.hash] {
                throw error
            } else {
                // Waited for already.
                try await folder.fetchObject(need.hash, to: file, timeout: .zero)
            }
            try engine.receive(need.resource, at: file, hash: need.hash, from: device)
            return true
        } catch let error as SyncFolderError {
            if error == .accessLost { throw error }
            let isMissing = error == .missing(need.hash)
            // Not counted when nothing is on its way.
            if need.isShared || !isMissing { missing[need.hash] = error }
            try engine.goWithout(need.resource, from: device, mayCome: !isMissing)
            return false
        }
    }
}
