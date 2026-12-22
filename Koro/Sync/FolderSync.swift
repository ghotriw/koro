import Foundation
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
    var books = BookStorage()
    /// Off, the device puts no audio in the folder and fetches none that is missing here.
    var syncsAudio = true
    /// How long to wait for downloads that do not come; nil for as long as usual.
    var patience: Duration?
    var didPut: (_ done: Int, _ total: Int) -> Void = { _, _ in }

    struct Outcome {
        /// The devices whose manifests were merged.
        var devices: [DeviceManifest.Header]
        /// Devices whose manifest is still in iCloud only.
        var waiting: [UUID]
        /// Objects that were not there or could not be downloaded.
        var missing: FolderMerge.Missing
        var published: FolderPublisher.Outcome
        /// The other devices' manifests before they were read.
        var stamp: SyncFolder.Stamp?

        /// Whether another run may bring more without anything new being published.
        var isIncomplete: Bool { !waiting.isEmpty || !missing.isEmpty }
    }

    /// - Throws: before anything changes when a manifest is of another version or library, or the folder is not
    ///   accessible; later when the library cannot be read or saved, or the task is cancelled. A run that throws
    ///   publishes nothing.
    func run() async throws -> Outcome {
        var folder = folder
        if let patience { folder.downloadTimeout = patience }
        let stamp = await folder.stamp(except: device.deviceID)
        guard let library = try await folder.library() else { throw SyncFolderError.missing("library.json") }
        guard library.libraryID == device.libraryID else { throw SyncFolderError.otherLibrary }
        let manifests = try await folder.manifests(of: device.libraryID, except: device.deviceID)
        var merge = FolderMerge(folder: folder, context: context, books: books)
        merge.fetchesMissingAudio = syncsAudio
        if let patience { (merge.timeout, merge.audioTimeout) = (patience, patience) }
        var sources = manifests.devices
        if let own = try await folder.manifest(of: device.deviceID, libraryID: device.libraryID),
            let library = SyncManifest.build(from: context), own.manifest.isAhead(of: library)
        {
            // The library here was erased, or replaced by an older one, since this device published. Its manifest can be
            // the only one that names those records, and publishing now would replace it.
            syncLog(.merge, "FolderSync: this device published records the library here lacks — taking them back")
            sources.append(own)
        }
        let missing = try await merge.run(sources)
        let published = try await FolderPublisher(
            folder: folder, context: context, books: books, putsAudio: syncsAudio,
            damaged: Set(missing.filter { $0.value == .damaged($0.key) }.keys),
            suspects: Set(manifests.devices.flatMap(\.damagedObjects)), didPut: didPut
        ).publish(as: device)
        return Outcome(
            devices: manifests.devices.map(\.header), waiting: manifests.waiting, missing: missing,
            published: published, stamp: stamp)
    }
}
