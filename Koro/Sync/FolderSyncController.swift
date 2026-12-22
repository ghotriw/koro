import Foundation
import Observation
import SwiftData

/// The app's sync through a folder: which folder, and one sync at a time. Everything the user is asked or told about it
/// comes from here.
@Observable
final class FolderSyncController {
    static let shared = FolderSyncController(access: SyncFolderAccess(), deviceID: P2PManager.ownPeerUUID)

    /// What a folder just picked turned out to hold. Nothing is created or joined until the user says so.
    enum Found: Equatable {
        case nothing
        case library(SyncLibrary)
    }

    struct Summary: Equatable {
        var date: Date
        /// The other devices, with the date each published.
        var devices: [Device]
        /// Devices whose manifest is still on its way.
        var waiting: Int
        /// Files that have not arrived or could not be read.
        var missing: Int
        /// Books and entries left out because their files here are damaged.
        var omitted: Int

        struct Device: Equatable, Identifiable {
            var id: UUID
            var name: String
            var publishedAt: Date
        }
    }

    private(set) var isConnected: Bool
    /// The name of the open folder, or of the one just picked.
    private(set) var folderName: String?
    private(set) var found: Found?
    /// The picked folder is being looked into, or a library created in it.
    private(set) var isPreparing = false
    private(set) var isSyncing = false
    /// Files put in the folder by the sync that runs, of how many.
    private(set) var progress: (done: Int, total: Int)?
    private(set) var summary: Summary?
    private(set) var error: String?
    /// Off to keep audio out of iCloud and fetch none that is missing here.
    var syncsAudio: Bool {
        didSet { defaults.set(!syncsAudio, forKey: Self.audioOffKey) }
    }

    private static let audioOffKey = "koro.syncFolder.audioOff"

    private let access: SyncFolderAccess
    private let deviceID: UUID
    private let defaults: UserDefaults
    private let books: BookStorage
    private let activity: LibraryActivity
    private var candidate: SyncFolder?
    private var task: Task<Void, Never>?

    init(
        access: SyncFolderAccess, deviceID: UUID, defaults: UserDefaults = .standard,
        books: BookStorage = BookStorage(),
        activity: LibraryActivity = .shared
    ) {
        self.access = access
        self.deviceID = deviceID
        self.defaults = defaults
        self.books = books
        self.activity = activity
        isConnected = access.connection != nil
        syncsAudio = !defaults.bool(forKey: Self.audioOffKey)
    }

    // MARK: - The folder

    /// Opens the connected folder, once. When it cannot be opened, the error says to choose it again.
    func open() {
        guard isConnected, access.folder == nil else { return }
        attempt { folderName = try access.restore()?.root.lastPathComponent }
    }

    /// Looks into a folder the user picked.
    func choose(_ url: URL) async {
        guard !isSyncing, !isPreparing else { return }
        cancelChoice()
        isPreparing = true
        defer { isPreparing = false }
        do {
            let folder = try access.choose(url)
            candidate = folder
            let library = try await folder.library()
            // Cancelled or disconnected meanwhile.
            guard candidate?.root == folder.root else { return }
            error = nil
            // The folder of this library again, after access to it was lost: nothing to ask.
            if let library, library.libraryID == access.connection?.libraryID {
                connect(folder, to: library)
            } else {
                found = library.map(Found.library) ?? .nothing
                folderName = url.lastPathComponent
            }
        } catch {
            cancelChoice()
            self.error = error.localizedDescription
        }
    }

    /// Makes the picked folder a new library.
    func createLibrary() async {
        guard found == .nothing, let folder = candidate, !isPreparing else { return }
        isPreparing = true
        defer { isPreparing = false }
        do {
            let library = try await folder.createLibrary()
            // Cancelled meanwhile: the folder has a library now, and choosing it again offers to join it.
            guard candidate?.root == folder.root else { return }
            connect(folder, to: library)
        } catch {
            self.error = error.localizedDescription
        }
    }

    /// Joins the library found in the picked folder.
    func join() {
        guard case .library(let library)? = found, let folder = candidate else { return }
        connect(folder, to: library)
    }

    func cancelChoice() {
        found = nil
        candidate = nil
        access.dropChoice()
        folderName = access.folder?.root.lastPathComponent
    }

    /// Stops syncing through the folder. Its files and the library here stay as they are.
    func disconnect() {
        task?.cancel()
        access.disconnect()
        isConnected = false
        found = nil
        candidate = nil
        folderName = nil
        summary = nil
        error = nil
    }

    private func connect(_ folder: SyncFolder, to library: SyncLibrary) {
        attempt { try access.connect(folder, to: library) }
        isConnected = access.connection != nil
        found = nil
        candidate = nil
        folderName = access.folder?.root.lastPathComponent
    }

    private func attempt(_ work: () throws -> Void) {
        do {
            try work()
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
    }

    // MARK: - Syncing

    var canSync: Bool { isConnected && access.folder != nil && !isSyncing && !isPreparing && found == nil }

    /// Runs one sync, unless one runs already. Tracked as library work, so erasing the library waits for its end.
    @discardableResult
    func sync(_ context: ModelContext) -> Task<Void, Never>? {
        guard canSync, let folder = access.folder, let connection = access.connection else { return nil }
        isSyncing = true
        progress = nil
        error = nil
        let sync = FolderSync(
            folder: folder, context: context,
            device: SyncDevice(
                libraryID: connection.libraryID, deviceID: deviceID, name: P2PManager.deviceName,
                generation: connection.generation),
            books: books, syncsAudio: syncsAudio, didPut: { [weak self] in self?.progress = ($0, $1) })
        syncLog(.started, "Folder sync started — own ID: \(deviceID)")
        let task = activity.run { [weak self] in
            let result: Result<FolderSync.Outcome, any Error>
            do { result = .success(try await sync.run()) } catch { result = .failure(error) }
            self?.finish(result, libraryID: connection.libraryID)
        }
        self.task = task
        return task
    }

    func cancel() { task?.cancel() }

    private func finish(_ result: Result<FolderSync.Outcome, any Error>, libraryID: UUID) {
        isSyncing = false
        progress = nil
        task = nil
        // Disconnected meanwhile: this outcome is of a folder no longer in use.
        guard access.connection?.libraryID == libraryID else { return }
        switch result {
        case .success(let outcome):
            access.published(generation: outcome.published.generation)
            summary = Summary(
                date: .now,
                devices: outcome.devices.map {
                    .init(id: $0.deviceID, name: $0.deviceName, publishedAt: $0.publishedAt)
                },
                waiting: outcome.waiting.count, missing: outcome.missing.count,
                omitted: outcome.published.omitted.count)
            for (hash, reason) in outcome.missing {
                syncLog(.waiting, "Object \(hash.prefix(8)): \(reason.localizedDescription)")
            }
            syncLog(
                .finished,
                "Folder sync done: \(outcome.devices.count) other devices, \(outcome.missing.count) files missing, generation \(outcome.published.generation)"
            )
        case .failure(is CancellationError):
            syncLog(.stopped, "Folder sync cancelled")
        case .failure(let error):
            syncLog(.error, "Folder sync failed: \(error)")
            self.error = error.localizedDescription
        }
    }
}
