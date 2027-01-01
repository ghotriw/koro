import KoroBindings
import SwiftUI
import Synchronization

/// Shares the library through a folder the user chose. Choosing one changes nothing: the user then creates a library in it, or joins the one
/// that is there.
@Observable
final class SyncModel {
    struct Summary {
        let date: Date
        let outcome: SyncOutcome
    }

    /// What was found in a folder the user picked, until they say what to do with it.
    struct Found {
        enum Kind { case nothing, library(String) }
        let name: String
        let kind: Kind
        fileprivate let folder: OpenFolder
    }

    private(set) var isConnected: Bool
    /// None while the folder cannot be opened.
    private(set) var folderName: String?
    private(set) var found: Found?
    private(set) var isLooking = false
    /// Set when the user gives up the folder they are choosing. None while they are not.
    private var choice: Flag?
    var isChoosing: Bool { choice != nil }
    private(set) var isSyncing = false
    /// None before the first step.
    private(set) var step: SyncStep?
    /// Of the last sync that came to its end, since the launch.
    private(set) var summary: Summary?
    private(set) var problem: String?
    var syncsAudio: Bool { didSet { defaults.set(!syncsAudio, forKey: Self.audioOff) } }

    /// Stores what the user did until now, as where they read in an open text.
    @ObservationIgnored var stores: () async -> Void = {}

    private static let audioOff = "syncsNoAudio"
    @ObservationIgnored private let core: any KoroSyncProtocol
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let background: (any BackgroundTime)?
    @ObservationIgnored private let isStopped = Flag()
    @ObservationIgnored private var connection: FolderConnection?
    @ObservationIgnored private var folder: OpenFolder?
    /// Seconds to wait for downloads when nothing comes any more.
    @ObservationIgnored private let patience: Double
    @ObservationIgnored private let allowsCopies: Bool

    /// `allowsCopies` is for tests, whose folders are in the container of the app.
    init(
        _ core: any KoroSyncProtocol, defaults: UserDefaults = .standard, background: (any BackgroundTime)? = nil, patience: Double = 60,
        allowsCopies: Bool = false
    ) {
        (self.core, self.defaults, self.background) = (core, defaults, background)
        (self.patience, self.allowsCopies) = (patience, allowsCopies)
        syncsAudio = !defaults.bool(forKey: Self.audioOff)
        connection = FolderConnection.stored(in: defaults)
        isConnected = connection != nil
    }

    /// The folder can be back, or gone, since the last time.
    func open() async {
        guard let connection, !isSyncing, !isLooking else { return }
        isLooking = true
        let opened = await blocking { connection.open() }
        isLooking = false
        if let now = opened?.1, now != connection {
            FolderConnection.store(now, in: defaults)
            self.connection = now
        }
        folder = opened?.0
        folderName = folder?.url.lastPathComponent
        if folder == nil { problem = SyncError.AccessLost.text } else if problem == SyncError.AccessLost.text { problem = nil }
    }

    /// Looks into a folder the user picked. The one in use stays until another is connected.
    func choose(_ url: URL) async {
        await choosing { isGivenUp in
            found = nil
            guard let picked = await blocking({ OpenFolder(url) }) else { throw SyncError.AccessLost }
            guard allowsCopies || !picked.isCopy else {
                throw SyncError.Failed(reason: String(localized: """
                    Koro was given a copy of the folder. In LiveContainer, turn on “Fix File Picker” and turn off “(Legacy) Fix File Picker” for \
                    Koro, then choose the folder again.
                    """))
            }
            let (core, files) = (core, CloudFolder(url, isStopped: isGivenUp))
            let state = try await blocking { try core.look(folder: files) }
            guard !isGivenUp.isSet else { return }
            switch state {
            case .library(let id):
                // The folder was moved, or access to it was lost.
                if connection?.library == id { return try await connect(picked, to: id, unless: isGivenUp) }
                if connection != nil { throw SyncError.OtherLibrary }
                found = Found(name: url.lastPathComponent, kind: .library(id), folder: picked)
            case .empty:
                if connection != nil { throw SyncError.NoLibrary(state: state) }
                found = Found(name: url.lastPathComponent, kind: .nothing, folder: picked)
            case .arriving, .severalLibraries, .otherFiles: throw SyncError.NoLibrary(state: state)
            }
        }
    }

    /// Also while the folder is looked into or a library is created in it. Nothing is connected then.
    func forgetChoice() {
        choice?.set(true)
        (found, problem) = (nil, nil)
    }

    /// The user agreed to what was found: creates the library, or joins the one that is there, and syncs.
    func connect() async {
        guard let found else { return }
        await choosing { isGivenUp in
            let id: String
            switch found.kind {
            case .library(let there): id = there
            case .nothing:
                let (core, files) = (core, CloudFolder(found.folder.url, isStopped: isGivenUp))
                do {
                    id = try await blocking { try core.createLibrary(folder: files) }
                } catch SyncError.NoLibrary(.library(let id)) where !isGivenUp.isSet {
                    // It came meanwhile, so the user is asked about that one.
                    self.found = Found(name: found.name, kind: .library(id), folder: found.folder)
                    return
                }
            }
            try await connect(found.folder, to: id, unless: isGivenUp)
            if !isGivenUp.isSet { self.found = nil }
        }
        if isConnected, self.found == nil { await sync() }
    }

    /// One at a time. What fails once the user gave it up is of no interest.
    private func choosing(_ work: (Flag) async throws -> Void) async {
        guard !isLooking, !isSyncing else { return }
        let isGivenUp = Flag()
        (isLooking, choice, problem) = (true, isGivenUp, nil)
        do { try await work(isGivenUp) } catch { if !isGivenUp.isSet { problem = error.text } }
        (isLooking, choice) = (false, nil)
    }

    private func connect(_ folder: OpenFolder, to library: String, unless isGivenUp: Flag) async throws {
        let connection = try await blocking { try FolderConnection(folder, library: library) }
        guard !isGivenUp.isSet else { return }
        FolderConnection.store(connection, in: defaults)
        (self.connection, self.folder) = (connection, folder)
        (isConnected, folderName, problem) = (true, folder.url.lastPathComponent, nil)
    }

    /// Leaves the library here and the files there as they are.
    func disconnect() {
        guard !isSyncing, !isLooking else { return }
        FolderConnection.store(nil, in: defaults)
        (connection, folder) = (nil, nil)
        (isConnected, folderName, summary, problem) = (false, nil, nil, nil)
    }

    func sync() async {
        guard !isSyncing, !isLooking, let connection else { return }
        if folder == nil { await open() }
        guard let folder, !isSyncing else { return }
        (isSyncing, step, problem) = (true, nil, nil)
        isStopped.set(false)
        // iOS gives it half a minute after the app is left. What it had merged stays, and the next one goes on from there.
        background?.hold { [weak self] in
            self?.stop()
            self?.background?.letGo()
        }
        defer {
            background?.letGo()
            (isSyncing, step) = (false, nil)
        }
        let options = SyncOptions(library: connection.library, deviceName: Self.deviceName, syncsAudio: syncsAudio, patience: patience)
        let listener = Listener(isStopped: isStopped) { [weak self] step in
            Task { @MainActor in if self?.isSyncing == true { self?.step = step } }
        }
        do {
            await stores()
            let (core, files) = (core, CloudFolder(folder.url, isStopped: isStopped))
            let outcome = try await blocking { try core.sync(folder: files, options: options, listener: listener) }
            summary = Summary(date: .now, outcome: outcome)
        } catch SyncError.Cancelled {
        } catch {
            if case SyncError.AccessLost = error { (self.folder, folderName) = (nil, nil) }
            // Whatever it was busy with failed because of that.
            if !isStopped.isSet { problem = error.text }
        }
    }

    func stop() { isStopped.set(true) }

    private static var deviceName: String {
        #if os(macOS)
            Host.current().localizedName ?? "Mac"
        #else
            UIDevice.current.name
        #endif
    }

    private nonisolated final class Listener: SyncListener {
        private let isStopped: Flag
        private let shows: @Sendable (SyncStep) -> Void
        /// While files are on their way the same is told again and again.
        private let last = Mutex<SyncStep?>(nil)

        init(isStopped: Flag, shows: @escaping @Sendable (SyncStep) -> Void) { (self.isStopped, self.shows) = (isStopped, shows) }

        func step(step: SyncStep) -> Bool {
            let isOther = last.withLock { last in
                defer { last = step }
                return last != step
            }
            if isOther { shows(step) }
            return !isStopped.isSet
        }
    }
}

extension SyncError {
    /// For the user, who chose a folder and may have to choose another.
    nonisolated var text: String {
        switch self {
        case .AccessLost: String(localized: "Koro can no longer open the folder. Choose it again.")
        case .FolderFull: String(localized: "There is no more room in iCloud Drive.")
        case .OutOfSpace: String(localized: "There is no space left on this device.")
        case .OtherLibrary:
            String(localized: "The folder holds another library. Stop syncing first to share that one.")
        case .NoLibrary(let state):
            switch state {
            case .arriving: String(localized: "The library in this folder is still arriving from iCloud. Try again later. If you created it nowhere, choose another folder that is empty.")
            case .severalLibraries:
                String(localized: "The folder holds two libraries, created on two devices. Create one in an empty folder, and choose that on every device.")
            case .otherFiles: String(localized: "The folder holds other files. Create an empty folder for Koro and choose that.")
            case .empty, .library: String(localized: "The library is not in this folder. Choose the folder that holds it.")
            }
        case .Cancelled: String(localized: "The sync was stopped.")
        case .Busy: String(localized: "Another sync is still running.")
        case .Failed(let reason): reason.prefix(1).uppercased() + reason.dropFirst()
        }
    }
}
