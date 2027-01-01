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

    /// A device that was not forgotten, and why.
    struct NotForgotten {
        let device: SeenDevice
        let reason: DeviceKept
    }

    private(set) var isConnected: Bool { didSet { automatic?.reschedule() } }
    /// None while the folder cannot be opened.
    private(set) var folderName: String?
    private(set) var found: Found? { didSet { automatic?.reschedule() } }
    private(set) var isLooking = false { didSet { automatic?.reschedule() } }
    /// Set when the user gives up the folder they are choosing. None while they are not.
    private var choice: Flag?
    var isChoosing: Bool { choice != nil }
    /// The sync that runs.
    private var running: Task<Void, Never>?
    var isSyncing: Bool { running != nil }
    /// None before the first step.
    private(set) var step: SyncStep?
    /// Of the last sync that came to its end, since the launch.
    private(set) var summary: Summary?
    private(set) var problem: String?
    /// Until the user has answered.
    var notForgotten: NotForgotten?
    var syncsAudio: Bool {
        didSet {
            defaults.set(!syncsAudio, forKey: Self.audioOff)
            if syncsAudio != oldValue { automatic?.tell(.wanted) }
        }
    }
    /// Off, only when the user asks.
    var syncsAutomatically: Bool {
        didSet {
            defaults.set(!syncsAutomatically, forKey: Self.automaticOff)
            if syncsAutomatically != oldValue { automatic?.tell(.wanted) }
        }
    }

    /// Stores what the user did until now, as where they read in an open text.
    @ObservationIgnored var stores: () async -> Void = {}

    private static let audioOff = "syncsNoAudio"
    private static let automaticOff = "syncsOnlyByHand"
    /// None when only the user's own syncs run, as in most tests.
    @ObservationIgnored private(set) var automatic: AutomaticSync?
    @ObservationIgnored private let core: any KoroSyncProtocol
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let background: (any BackgroundTime)?
    @ObservationIgnored private let isStopped = Flag()
    @ObservationIgnored private var connection: FolderConnection?
    @ObservationIgnored private(set) var folder: OpenFolder?
    /// What takes a moment, and is no reason to refuse what the user asks for.
    @ObservationIgnored private var opening: Task<Void, Never>?
    /// How often the user stopped something.
    @ObservationIgnored private var stops = 0
    /// Removes copies that iCloud has, until it is stopped.
    @ObservationIgnored private var freeing: (task: Task<Void, Never>, isStopped: Flag)?
    /// Copies removed since the launch. If the system brings them back they stay: removing them again would never end.
    @ObservationIgnored private var freed: Set<String> = []
    @ObservationIgnored private var hasCopiesLeft = false
    @ObservationIgnored private let allowsCopies: Bool

    /// `allowsCopies` is for tests, whose folders are in the container of the app.
    init(
        _ core: any KoroSyncProtocol, defaults: UserDefaults = .standard, background: (any BackgroundTime)? = nil,
        schedule: (any KoroSyncScheduleProtocol)? = nil, allowsCopies: Bool = false
    ) {
        (self.core, self.defaults, self.background) = (core, defaults, background)
        self.allowsCopies = allowsCopies
        syncsAudio = !defaults.bool(forKey: Self.audioOff)
        syncsAutomatically = !defaults.bool(forKey: Self.automaticOff)
        connection = FolderConnection.stored(in: defaults)
        isConnected = connection != nil
        if let schedule { automatic = AutomaticSync(schedule, of: self) }
    }

    /// The folder can be back, or gone, since the last time.
    func open() async {
        guard isConnected, !isSyncing, !isLooking else { return }
        isLooking = true
        let task = Task {
            await reopen()
            (isLooking, opening) = (false, nil)
        }
        opening = task
        await task.value
    }

    private func reopen() async {
        guard let connection else { return }
        let opened = await blocking { connection.open() }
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

    /// One at a time, after the sync that runs: one can have begun while the dialog was open. What fails once the user gave it up is of no interest.
    private func choosing(_ work: (Flag) async throws -> Void) async {
        await opening?.value
        guard !isLooking else { return }
        let isGivenUp = Flag()
        (isLooking, choice, problem) = (true, isGivenUp, nil)
        await settle()
        do { if !isGivenUp.isSet { try await work(isGivenUp) } } catch { if !isGivenUp.isSet { problem = error.text } }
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
    func disconnect() async {
        // One can have begun while the user was asked.
        while isSyncing {
            stop()
            await settle()
        }
        await opening?.value
        guard !isLooking else { return }
        freeing?.isStopped.set(true)
        (freed, hasCopiesLeft) = ([], false)
        FolderConnection.store(nil, in: defaults)
        (connection, folder) = (nil, nil)
        (isConnected, folderName, summary, problem) = (false, nil, nil, nil)
    }

    /// What a sync by itself must not come between: the user is choosing a folder, or another one runs.
    var canSyncByItself: Bool { isConnected && syncsAutomatically && !isSyncing && !isLooking && found == nil }

    /// Returns when the sync that runs has ended.
    func settle() async { await running?.value }

    /// Runs one sync, unless one runs already. What the user agreed to waits for that one, and is dropped when they stop it.
    func sync(_ wish: SyncWish? = nil) async {
        let stops = stops
        while isSyncing {
            guard wish != nil else { return }
            await settle()
            guard stops == self.stops else { return }
        }
        if let opening {
            await opening.value
            return await sync(wish)
        }
        guard isConnected, !isLooking else { return }
        // Before anybody can see that it runs, and stop it.
        isStopped.set(false)
        let task = Task {
            let end = await run(wish)
            (running, step) = (nil, nil)
            background?.letGo()
            automatic?.tell(.ended(end))
        }
        running = task
        await task.value
    }

    private func run(_ wish: SyncWish?) async -> SyncEnd {
        (step, problem) = (nil, nil)
        automatic?.tell(.began)
        // iOS gives it half a minute after the app is left. What it had merged stays, and the next one goes on from there.
        background?.hold { [weak self] in
            self?.isStopped.set(true)
            self?.background?.letGo()
        }
        // It must not remove what this sync downloads.
        freeing?.isStopped.set(true)
        await freeing?.task.value
        // A book that waits for its last file needs the others again, unless this sync brings all.
        hasCopiesLeft = false
        if folder == nil { await reopen() }
        guard let folder, let connection else { return .failed }
        let options = SyncOptions(library: connection.library, deviceName: Self.deviceName, syncsAudio: syncsAudio, wish: wish)
        let listener = Listener(isStopped: isStopped, hurries: automatic?.hurries) { [weak self] step in
            Task { @MainActor in if self?.isSyncing == true { self?.step = step } }
        }
        do {
            await stores()
            let (core, files) = (core, CloudFolder(folder.url, isStopped: isStopped))
            let outcome = try await blocking { try core.sync(folder: files, options: options, listener: listener) }
            answer(wish, outcome)
            summary = Summary(date: .now, outcome: outcome)
            if outcome.isComplete { freeCopies() }
            return outcome.isComplete ? .complete : .incomplete
        } catch SyncError.Cancelled {
            return .stopped
        } catch {
            if case SyncError.AccessLost = error { (self.folder, folderName) = (nil, nil) }
            // Whatever it was busy with failed because of that.
            if isStopped.isSet { return .stopped }
            problem = error.text
            return .failed
        }
    }

    private func answer(_ wish: SyncWish?, _ outcome: SyncOutcome) {
        switch wish {
        case .cleanUp where outcome.space == nil:
            problem = String(localized: """
                Nothing was deleted: what another device needs is not known yet. Try again later.
                """)
        case .forget(let id, _):
            let device = (outcome.devices + (summary?.outcome.devices ?? [])).first { $0.id == id }
            if let reason = outcome.kept, let device { notForgotten = NotForgotten(device: device, reason: reason) }
        default: break
        }
    }

    func stop() {
        stops += 1
        isStopped.set(true)
    }

    /// Whether another device published since the last sync.
    func hasNews() async -> Bool {
        guard let folder else { return false }
        let (core, files) = (core, CloudFolder(folder.url))
        return (try? await blocking { try core.hasNews(folder: files) }) ?? false
    }

    /// Goes on with the copies that iCloud did not have yet.
    func freeCopiesLeft() { if hasCopiesLeft, !isSyncing { freeCopies() } }

    /// The library has files of its own, so the copies of iCloud Drive on this device only take room.
    private func freeCopies() {
        guard let folder, freeing?.isStopped.isSet != false else { return }
        let isStopped = Flag()
        let task = Task {
            let (files, kept) = (CloudFolder(folder.url, isStopped: isStopped), freed)
            let (gone, areLeft) = await blocking { files.freeCopies(except: kept) }
            freed.formUnion(gone)
            hasCopiesLeft = areLeft
            isStopped.set(true)
        }
        freeing = (task, isStopped)
    }

    private static var deviceName: String {
        #if os(macOS)
            Host.current().localizedName ?? "Mac"
        #else
            UIDevice.current.name
        #endif
    }

    private nonisolated final class Listener: SyncListener {
        private let isStopped: Flag
        private let hurries: Flag?
        private let shows: @Sendable (SyncStep) -> Void
        /// While files are on their way the same is told again and again.
        private let last = Mutex<SyncStep?>(nil)

        init(isStopped: Flag, hurries: Flag?, shows: @escaping @Sendable (SyncStep) -> Void) {
            (self.isStopped, self.hurries, self.shows) = (isStopped, hurries, shows)
        }

        func step(step: SyncStep) -> SyncPace {
            let isOther = last.withLock { last in
                defer { last = step }
                return last != step
            }
            if isOther { shows(step) }
            return isStopped.isSet ? .stop : hurries?.isSet == true ? .hurry : .go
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
