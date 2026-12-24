import Foundation
import KoroLibrary
import SwiftData

/// This device in the library of a sync folder.
nonisolated struct SyncDevice: Equatable, Sendable {
    let libraryID: UUID
    let deviceID: UUID
    var name: String
    /// The generation it published last.
    var generation: UInt64 = 0
}

/// One sync through the folder: takes what the other devices published, then publishes this one's library.
@MainActor
struct FolderSync {
    let folder: SyncFolder
    let context: ModelContext
    let device: SyncDevice
    let itemsInUse: ItemsInUse
    var books = BookStorage()
    /// Off, the device puts no audio in the folder and fetches none that is missing here.
    var syncsAudio = true
    /// How long to wait for downloads that do not come; nil for as long as usual.
    var patience: Duration?
    /// What is known of objects nobody needs, from earlier runs.
    var unneeded = FolderCleanup.Unneeded()
    /// Deletes all of them now, not only those that have not been needed for long.
    var cleansUpNow = false
    /// A device to take out of the library once everything it published is here.
    var forgets: UUID?
    /// Also when something of it is not.
    var forgetsAnyway = false
    /// Goes on without versions of this device's own manifest that cannot be read, which holds up every sync otherwise.
    var goesWithoutVersions = false
    /// Replaces this device's own manifest if it is damaged. What only that one names is lost: the user decides.
    var replacesDamaged = false
    var hooks = SyncEngine.Hooks()
    var didPut: (_ done: Int, _ total: Int) -> Void = { _, _ in }

    struct Outcome {
        /// The devices whose manifests were merged.
        var devices: [DeviceManifest.Header]
        /// Devices whose manifest is still in iCloud only.
        var waiting: [UUID]
        /// Objects that were not there or could not be downloaded.
        var missing: FolderMerge.Missing
        var published: FolderPublisher.Outcome
        /// Nil when it is not known what the devices need: a manifest is not here, or time is short.
        var cleanup: FolderCleanup.Outcome?
        /// Set when the device was not forgotten.
        var forgetProblem: ForgetProblem?
        /// The other devices' manifests before they were read.
        var stamp: SyncFolder.Stamp?

        /// Whether another run may bring more without anything new being published.
        var isIncomplete: Bool { !waiting.isEmpty || !missing.isEmpty }
    }

    /// - Throws: before anything changes when a manifest is of another version or library, or the folder is not
    ///   accessible; later when the library cannot be read or saved, or the task is cancelled. A run that throws
    ///   publishes nothing.
    func run() async throws -> Outcome {
        let interval = BooksPerf.begin("sync")
        var result = "stopped"
        defer { interval.end(result) }
        let outcome = try await runUntilPublished()
        result = outcome.isIncomplete ? "incomplete" : "complete"
        return outcome
    }

    private func runUntilPublished() async throws -> Outcome {
        for _ in 0..<2 {
            do {
                return try await attempt()
            } catch SyncFolderError.recordChanged {
                // It can name what the library here lacks: merged first, from the start.
                syncLog(.merge, "FolderSync: this device's manifest changed meanwhile — once more")
            }
        }
        return try await attempt()
    }

    private func attempt() async throws -> Outcome {
        var folder = folder
        if let patience { folder.downloadTimeout = patience }
        let stamp = await folder.stamp(except: device.deviceID)
        guard let library = try await folder.library() else { throw SyncFolderError.missing("library.json") }
        guard library.libraryID == device.libraryID else { throw SyncFolderError.otherLibrary }
        if let forgets, try await folder.isUnusable(manifestOf: forgets, libraryID: device.libraryID) {
            // It would stop this sync, like every other. Nothing of it can be taken, so nothing is waited for.
            guard forgetsAnyway else { throw NotForgotten(problem: .isUnusable) }
            try await folder.removeManifest(of: forgets)
            syncLog(.deleted, "FolderSync: the unusable manifest of device \(forgets) deleted, as the user asked")
        }
        let manifests = try await folder.manifests(of: device.libraryID, except: device.deviceID)
        var merge = FolderMerge(folder: folder, context: context, itemsInUse: itemsInUse, books: books)
        merge.fetchesMissingAudio = syncsAudio
        merge.hooks = hooks
        if let patience { (merge.timeout, merge.audioTimeout) = (patience, patience) }
        var sources = manifests.devices
        let own = try await folder.manifest(
            of: device.deviceID, libraryID: device.libraryID, lastGeneration: device.generation,
            goesWithout: goesWithoutVersions, replacesDamaged: replacesDamaged)
        if let own, let library = SyncManifest.build(from: context),
            try own.manifest.isAhead(of: library) || own.manifest.hasLaterFields(than: library)
                || isMissingFiles(of: own.manifest)
        {
            // The library here was erased, or replaced by an older one, since this device published. Its manifest can be
            // the only one that names those records. What does not come now stays in it (`FolderPublisher.previous`).
            syncLog(.merge, "FolderSync: this device published records the library here lacks — taking them back")
            sources.append(own)
        }
        let missing = try await merge.run(sources)
        let publishing = BooksPerf.begin("sync.publish")
        let published = try await FolderPublisher(
            folder: folder, context: context, books: books, previous: own?.manifest,
            replacesDamaged: replacesDamaged,
            basis: .init(header: own?.header, goesWithout: goesWithoutVersions), putsAudio: syncsAudio,
            damaged: Set(missing.filter { $0.value == .damaged($0.key) }.keys),
            suspects: Set(manifests.devices.flatMap(\.damagedObjects)), didPut: didPut
        ).publish(as: device)
        publishing.end()
        var outcome = Outcome(
            devices: manifests.devices.map(\.header), waiting: manifests.waiting, missing: missing,
            published: published, stamp: stamp)
        if let forgets {
            outcome.forgetProblem = try await forget(forgets, merged: manifests.devices, missing: missing)
            if outcome.forgetProblem == nil {
                syncLog(.deleted, "FolderSync: device \(forgets) forgotten")
                outcome.devices.removeAll { $0.deviceID == forgets }
                outcome.waiting.removeAll { $0 == forgets }
                outcome.stamp?.remove(forgets)
            }
        }
        if patience == nil, let named = published.named {
            outcome.cleanup = await FolderCleanup(folder: folder, unneeded: unneeded, isImmediate: cleansUpNow)
                .run(as: device, local: named)
            if let deleted = outcome.cleanup?.deleted, deleted > 0 {
                syncLog(.deleted, "FolderSync: \(deleted) files nobody needs deleted from the folder")
            }
        }
        return outcome
    }

    /// Whether a file the library here lacks is one this device put in the folder. No other device may name it.
    private func isMissingFiles(of own: SyncManifest) throws -> Bool {
        let covers = Dictionary(own.folders.map { ($0.id, $0.coverHash) }, uniquingKeysWith: { first, _ in first })
        for folder in try context.fetch(FetchDescriptor<Folder>()) {
            guard let hash = folder.awaitedCoverHash, covers[folder.id] == hash else { continue }
            if try self.folder.hasObject(hash) { return true }
        }
        guard syncsAudio else { return false }
        let audio = Dictionary(
            own.entries.filter(\.audioIsShared).map { ($0.id, $0.audioHash) }, uniquingKeysWith: { first, _ in first })
        guard !audio.isEmpty else { return false }
        return try context.fetch(FetchDescriptor<Entry>()).contains {
            $0.localAudioState == .missing && $0.audioHash != nil && audio[$0.id] == $0.audioHash
        }
    }

    /// Takes the device out of the library, unless something it shared is not here and the user did not agree to lose it.
    private func forget(
        _ id: UUID, merged: [DeviceManifest], missing: FolderMerge.Missing
    ) async throws -> ForgetProblem? {
        if !forgetsAnyway {
            guard let theirs = merged.first(where: { $0.header.deviceID == id }) else { return .isArriving }
            // As they are now: the merge and the publication can have taken long.
            let now = try await folder.manifests(of: device.libraryID, except: UUID())
            guard now.devices.first(where: { $0.header.deviceID == id })?.header == theirs.header,
                let own = now.devices.first(where: { $0.header.deviceID == device.deviceID })
            else { return .isArriving }
            // What this device could not publish, others would not know either.
            guard !theirs.manifest.isAhead(of: own.manifest),
                let needed = FolderCleanup.needed(by: [theirs.manifest]), needed.isDisjoint(with: missing.keys),
                try !hasOwnRecordings(theirs.manifest)
            else { return .hasMore }
        }
        try await folder.removeManifest(of: id)
        return nil
    }

    /// Two devices with different recordings of an entry each keep their own, whichever record is newer.
    private func hasOwnRecordings(_ manifest: SyncManifest) throws -> Bool {
        let entries = Dictionary(
            try context.fetch(FetchDescriptor<Entry>()).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return manifest.entries.contains { record in
            guard let hash = record.audioHash, record.audioOrigin?.generated == nil, let entry = entries[record.id]
            else { return false }
            return entry.audioHash != hash && !entry.deletedRecordings.contains(hash)
        }
    }
}
