import Foundation
import Observation
import SwiftData

#if os(iOS)
    import UIKit
#endif

/// The app's sync through a folder: which folder, and one sync at a time. Everything the user is asked or told about it
/// comes from here.
@Observable
public final class FolderSyncController {
    /// What a folder just picked turned out to hold. Nothing is created or joined until the user says so.
    public enum Found: Equatable {
        case nothing
        case library(SyncLibrary)
    }

    public struct Summary: Equatable {
        public var date: Date
        /// The other devices, with the date each published. Those whose manifest is on its way are last.
        public var devices: [Device]
        /// Devices whose manifest is still on its way.
        public var waiting: Int
        /// Files that have not arrived or could not be read.
        public var missing: Int
        /// The size of the files in the folder that no device needs. Nil when it is not known.
        public var unneeded: Int64?
        /// Books and entries left out because their files here are damaged.
        public var omitted: Int

        public struct Device: Equatable, Identifiable {
            public var id: UUID
            public var name: String
            /// Nil when its manifest has not been read.
            public var publishedAt: Date?
        }
    }

    public private(set) var isConnected: Bool
    /// The name of the open folder, or of the one just picked.
    public private(set) var folderName: String?
    public private(set) var found: Found?
    /// The picked folder is being looked into, or a library created in it.
    public private(set) var isPreparing = false
    /// A folder was picked while a sync ran, and is looked into when that ends.
    public private(set) var waitsToChoose = false
    public private(set) var isSyncing = false
    /// Files put in the folder by the sync that runs, of how many.
    public private(set) var progress: (done: Int, total: Int)?
    public private(set) var summary: Summary?
    /// The other devices, as the last sync found them, also one that failed.
    public private(set) var devices: [Summary.Device] = []
    /// What the folder's files take, once it is known.
    public private(set) var usage: SyncFolder.Usage?
    public private(set) var error: String?
    /// The device the user asked to forget and why it is still there, until they answer.
    public var notForgotten: (device: Summary.Device, problem: ForgetProblem)?
    /// What this device published last is damaged, and the user may have it replaced.
    public private(set) var canReplaceRecord = false
    /// Off to keep audio out of iCloud and fetch none that is missing here.
    public var syncsAudio: Bool {
        didSet {
            defaults.set(!syncsAudio, forKey: Self.audioOffKey)
            if syncsAudio != oldValue { onEvent?(.settingsChanged) }
        }
    }
    /// Off to sync only when the user asks.
    public var syncsAutomatically: Bool {
        didSet {
            defaults.set(!syncsAutomatically, forKey: Self.automaticOffKey)
            if syncsAutomatically != oldValue { onEvent?(.settingsChanged) }
        }
    }

    private static let audioOffKey = "koro.syncFolder.audioOff"
    private static let automaticOffKey = "koro.syncFolder.automaticOff"
    private static let unneededKey = "koro.syncFolder.unneeded"

    private var unneeded: FolderCleanup.Unneeded {
        get {
            defaults.data(forKey: Self.unneededKey)
                .flatMap { try? JSONDecoder().decode(FolderCleanup.Unneeded.self, from: $0) } ?? .init()
        }
        set {
            guard newValue != unneeded else { return }
            defaults.set(try? JSONEncoder().encode(newValue), forKey: Self.unneededKey)
        }
    }

    private static let namesKey = "koro.syncFolder.deviceNames"
    private static let unreadKey = "koro.syncFolder.unreadVersion"

    /// The names the other devices had last: one whose manifest is not here can still be told and forgotten.
    private var deviceNames: [String: String] {
        get { defaults.dictionary(forKey: Self.namesKey) as? [String: String] ?? [:] }
        set { if newValue != deviceNames { defaults.set(newValue, forKey: Self.namesKey) } }
    }

    /// Syncs that a version of this device's own manifest held up, because it could not be read. It can name records of a
    /// library that was lost, so it is waited for, but not for ever.
    struct UnreadVersion: Codable, Equatable {
        static let enoughRuns = 3
        static let longEnough: TimeInterval = 24 * 3600

        private(set) var since: Date
        private(set) var runs = 0

        init(now: Date = .now) { since = now }

        mutating func add(now: Date = .now) {
            runs += 1
            // A clock set back must not make it wait longer.
            since = min(since, now)
        }

        func isGivenUp(now: Date = .now) -> Bool {
            runs >= Self.enoughRuns && now.timeIntervalSince(since) >= Self.longEnough
        }
    }

    private var unreadVersion: UnreadVersion? {
        get {
            defaults.data(forKey: Self.unreadKey).flatMap { try? JSONDecoder().decode(UnreadVersion.self, from: $0) }
        }
        set {
            guard newValue != unreadVersion else { return }
            defaults.set(newValue.flatMap { try? JSONEncoder().encode($0) }, forKey: Self.unreadKey)
        }
    }

    enum Event {
        case connected, disconnected, settingsChanged, began
        /// With the other devices' manifests as the sync found them, unless it failed.
        case ended(SyncSchedule.End, SyncFolder.Stamp?)
    }

    /// For `AutomaticSync`, which decides when the next one runs.
    @ObservationIgnored var onEvent: ((Event) -> Void)?

    /// The connected folder, open.
    public var folder: SyncFolder? { access.folder }

    private let access: SyncFolderAccess
    /// Nil while the system does not tell it.
    var deviceID: UUID? {
        if knownID == nil { knownID = findID() }
        return knownID
    }
    @ObservationIgnored private var knownID: UUID?
    private let findID: () -> UUID?
    private let defaults: UserDefaults
    private let books: BookStorage
    private let activity: LibraryActivity
    let itemsInUse: ItemsInUse
    private var candidate: SyncFolder?
    private var choiceID: UUID?
    private var freeing: Task<Void, Never>?
    private var freeingID: UUID?
    /// What the user asked for while a sync ran.
    private var queued: (() -> Void)?
    /// Copies of files iCloud did not have yet stay to be removed.
    private var hasCopiesToFree = false
    /// Removed since the launch. If the system brings them back, they stay: removing them again would never end.
    private var freed: Set<String> = []
    /// The sync that runs.
    private(set) var task: Task<Void, Never>?

    public init(
        access: SyncFolderAccess, deviceID: @escaping () -> UUID?, defaults: UserDefaults = .standard,
        books: BookStorage = BookStorage(), activity: LibraryActivity, itemsInUse: ItemsInUse
    ) {
        self.access = access
        findID = deviceID
        self.defaults = defaults
        self.books = books
        self.activity = activity
        self.itemsInUse = itemsInUse
        isConnected = access.connection != nil
        syncsAudio = !defaults.bool(forKey: Self.audioOffKey)
        syncsAutomatically = !defaults.bool(forKey: Self.automaticOffKey)
    }

    // MARK: - The folder

    /// Opens the connected folder, once. When it cannot be opened, the error says to choose it again.
    public func open() {
        if !isConnected, access.connection != nil {
            // Launched before the device was first unlocked, when the settings could not be read.
            isConnected = true
            syncsAudio = !defaults.bool(forKey: Self.audioOffKey)
            syncsAutomatically = !defaults.bool(forKey: Self.automaticOffKey)
        }
        guard isConnected, access.folder == nil else { return }
        attempt { folderName = try access.restore()?.root.lastPathComponent }
    }

    /// Looks into a folder the user picked.
    public func choose(_ url: URL) async {
        guard !isPreparing else { return }
        cancelChoice()
        let id = UUID()
        choiceID = id
        // An automatic one can have begun while the picker was open.
        while isSyncing {
            waitsToChoose = true
            await task?.value
            // Cancelled, disconnected or another one picked meanwhile.
            guard choiceID == id else { return }
        }
        waitsToChoose = false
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
    public func createLibrary() async {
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
    public func join() {
        guard case .library(let library)? = found, let folder = candidate else { return }
        connect(folder, to: library)
    }

    public func cancelChoice() {
        choiceID = nil
        waitsToChoose = false
        found = nil
        candidate = nil
        access.dropChoice()
        folderName = access.folder?.root.lastPathComponent
    }

    /// Stops syncing through the folder. Its files and the library here stay as they are.
    public func disconnect() {
        task?.cancel()
        access.disconnect()
        isConnected = false
        choiceID = nil
        waitsToChoose = false
        found = nil
        candidate = nil
        folderName = nil
        summary = nil
        devices = []
        error = nil
        canReplaceRecord = false
        queued = nil
        notForgotten = nil
        freeing?.cancel()
        (usage, hasCopiesToFree, freed) = (nil, false, [])
        for key in [Self.unneededKey, Self.namesKey, Self.unreadKey] { defaults.removeObject(forKey: key) }
        onEvent?(.disconnected)
    }

    private func connect(_ folder: SyncFolder, to library: SyncLibrary) {
        attempt { try access.connect(folder, to: library) }
        isConnected = access.connection != nil
        found = nil
        candidate = nil
        folderName = access.folder?.root.lastPathComponent
        if isConnected { onEvent?(.connected) }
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

    public var canSync: Bool { isConnected && access.folder != nil && !isSyncing && !isPreparing && found == nil }

    /// Runs one sync, unless one runs already. Tracked as library work, so erasing the library waits for its end.
    /// - Parameters: as in `FolderSync`. Those that delete something need the user's word.
    @discardableResult
    public func sync(
        _ context: ModelContext, patience: Duration? = nil, cleansUpNow: Bool = false,
        forgets: Summary.Device? = nil, forgetsAnyway: Bool = false, replacesRecord: Bool = false
    ) -> Task<Void, Never>? {
        if isSyncing, cleansUpNow || forgets != nil || replacesRecord {
            // Another one began while the user was asked.
            queued = { [weak self] in
                self?.sync(
                    context, cleansUpNow: cleansUpNow, forgets: forgets, forgetsAnyway: forgetsAnyway,
                    replacesRecord: replacesRecord)
            }
            return nil
        }
        guard canSync, let folder = access.folder, let connection = access.connection else { return nil }
        guard let deviceID else {
            error = "This device cannot be told from the others until it is unlocked. Try again later."
            return nil
        }
        isSyncing = true
        progress = nil
        onEvent?(.began)
        let sync = FolderSync(
            folder: folder, context: context,
            device: SyncDevice(
                libraryID: connection.libraryID, deviceID: deviceID, name: DeviceIdentity.name,
                generation: connection.generation),
            itemsInUse: itemsInUse, books: books, syncsAudio: syncsAudio, patience: patience, unneeded: unneeded,
            cleansUpNow: cleansUpNow, forgets: forgets?.id, forgetsAnyway: forgetsAnyway,
            goesWithoutVersions: patience == nil && unreadVersion?.isGivenUp() == true,
            replacesDamaged: replacesRecord,
            didPut: { [weak self] in self?.progress = ($0, $1) })
        syncLog(.started, "Folder sync started — own ID: \(deviceID)")
        let freeing = freeing
        freeing?.cancel()
        hasCopiesToFree = false
        let time = BackgroundTime { [weak self] in self?.cancel() }
        let task = activity.run { [weak self] in
            defer { time.end() }
            // It must not remove what this sync downloads.
            await freeing?.value
            let result: Result<FolderSync.Outcome, any Error>
            var others: [UUID]?
            do {
                result = .success(try await sync.run())
            } catch {
                result = .failure(error)
                others = await folder.otherDevices(than: deviceID)
            }
            self?.finish(
                result, libraryID: connection.libraryID, cleansUpNow: cleansUpNow, forgets: forgets, others: others)
            self?.runQueued()
        }
        self.task = task
        return task
    }

    /// Stops the sync that runs, and what the user asked for meanwhile.
    public func cancel() {
        queued = nil
        task?.cancel()
    }

    /// Why audio that is missing here does not come with the next sync; nil when it does.
    public var audioObstacle: String? {
        if !isConnected { return "Connect a sync folder in iCloud Drive to get it." }
        return syncsAudio ? nil : "Turn on Sync Audio on the sync screen to get it."
    }

    private func runQueued() {
        let next = queued
        queued = nil
        next?()
    }

    private func finish(
        _ result: Result<FolderSync.Outcome, any Error>, libraryID: UUID, cleansUpNow: Bool,
        forgets: Summary.Device?, others: [UUID]?
    ) {
        isSyncing = false
        progress = nil
        task = nil
        // Disconnected meanwhile: this outcome is of a folder no longer in use.
        guard access.connection?.libraryID == libraryID else {
            onEvent?(.ended(.stopped, nil))
            return
        }
        switch result {
        case .success(let outcome):
            error = nil
            canReplaceRecord = false
            if let forgets, let problem = outcome.forgetProblem {
                notForgotten = (forgets, problem)
            } else if cleansUpNow, outcome.cleanup == nil {
                error =
                    "Nothing was deleted: the changes of another device have not arrived yet, so Koro cannot tell what it "
                    + "needs. Try again later."
            }
            if let cleanup = outcome.cleanup { unneeded = cleanup.unneeded }
            unreadVersion = nil
            access.published(generation: outcome.published.generation)
            devices =
                outcome.devices.map {
                    Summary.Device(id: $0.deviceID, name: $0.deviceName, publishedAt: $0.publishedAt)
                } + outcome.waiting.map(unread)
            deviceNames = Dictionary(
                devices.map { ($0.id.uuidString, $0.name) }, uniquingKeysWith: { first, _ in first })
            summary = Summary(
                date: .now, devices: devices,
                waiting: outcome.waiting.count, missing: outcome.missing.count,
                unneeded: outcome.cleanup?.remaining, omitted: outcome.published.omitted.count)
            for (hash, reason) in outcome.missing {
                syncLog(.waiting, "Object \(hash.prefix(8)): \(reason.localizedDescription)")
            }
            syncLog(
                .finished,
                "Folder sync done: \(outcome.devices.count) other devices, \(outcome.missing.count) files missing, generation \(outcome.published.generation)"
            )
            // A book that waits for its last file needs the others again.
            if outcome.missing.isEmpty { freeCopies() } else { measure() }
            onEvent?(.ended(outcome.isIncomplete ? .incomplete : .complete, outcome.stamp))
        case .failure(is CancellationError):
            syncLog(.stopped, "Folder sync cancelled")
            onEvent?(.ended(.stopped, nil))
        case .failure(let failure):
            if let others { devices = others.map { id in devices.first { $0.id == id } ?? unread(id) } }
            var error = failure
            if let forgets, let answer = failure as? NotForgotten {
                notForgotten = (forgets, answer.problem)
                // As a sync that forgets nothing says.
                error = SyncFolderError.damaged("\(forgets.id.uuidString).json")
            }
            syncLog(.error, "Folder sync failed: \(error)")
            canReplaceRecord = error as? SyncFolderError == .recordDamaged
            if case SyncFolderError.versionNotDownloaded = error {
                var unread = unreadVersion ?? UnreadVersion()
                unread.add()
                unreadVersion = unread
            }
            self.error = error.localizedDescription
            onEvent?(.ended(.failed, nil))
        }
    }

    private func unread(_ id: UUID) -> Summary.Device {
        Summary.Device(id: id, name: deviceNames[id.uuidString] ?? "Device \(id.uuidString.prefix(8))")
    }
}

extension FolderSyncController {
    // MARK: - Space

    /// Finds out what the folder's files take.
    public func measure() {
        guard let folder, !isSyncing, freeing == nil else { return }
        runFreeing {
            let usage = await folder.usage()
            if !Task.isCancelled, let usage { self.usage = usage }
        }
    }

    /// Goes on with the copies that were not uploaded when the last sync ended.
    func freeUploadedCopies() {
        if hasCopiesToFree, !isSyncing, freeing == nil { freeCopies() }
    }

    private func freeCopies() {
        guard let folder else { return }
        let kept = freed
        runFreeing {
            let result = await folder.freeLocalCopies(except: kept)
            let usage = Task.isCancelled ? nil : await folder.usage()
            guard !Task.isCancelled else { return }
            self.freed.formUnion(result.hashes)
            self.hasCopiesToFree = result.notUploaded > 0
            if let usage { self.usage = usage }
        }
    }

    /// One at a time; also one that was cancelled makes way for the next.
    private func runFreeing(_ work: @escaping () async -> Void) {
        freeing?.cancel()
        let id = UUID()
        freeingID = id
        freeing = Task {
            await work()
            if freeingID == id { freeing = nil }
        }
    }
}

/// Time to finish what runs when the user leaves the app. The Mac needs none.
private final class BackgroundTime {
    #if os(iOS)
        private var id = UIBackgroundTaskIdentifier.invalid

        /// - Parameter expired: the time is over; what runs must end at once.
        init(expired: @escaping () -> Void) {
            id = UIApplication.shared.beginBackgroundTask(withName: "KoroSync") { [weak self] in
                expired()
                self?.end()
            }
        }

        func end() {
            guard id != .invalid else { return }
            UIApplication.shared.endBackgroundTask(id)
            id = .invalid
        }
    #else
        init(expired: @escaping () -> Void) {}
        func end() {}
    #endif
}
