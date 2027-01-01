import KoroBindings
import SwiftUI

enum AppAppearance: String, CaseIterable {
    case system = "System"
    case light = "Light"
    case dark = "Dark"

    var scheme: ColorScheme? {
        switch self {
        case .system: nil
        case .light: .light
        case .dark: .dark
        }
    }
}

@main
struct KoroApp: App {
    #if os(macOS)
        @NSApplicationDelegateAdaptor private var delegate: Delegate
    #else
        @Environment(\.scenePhase) private var phase
    #endif
    @AppStorage("appearance") private var appearance = AppAppearance.system
    @State private var launcher = Launcher.shared

    var body: some Scene {
        WindowGroup {
            Group {
                switch launcher.state {
                case .opening: Color.clear
                case .open(let library): LibraryWindow().environment(library)
                case .failed(let error): NotOpened(error: error, launcher: launcher)
                }
            }
            #if os(macOS)
                .frame(minWidth: 420, minHeight: 480)
            #endif
            .preferredColorScheme(appearance.scheme)
            .onOpenURL { launcher.open(file: $0) }
        }
        #if os(iOS)
            .onChange(of: phase) {
                switch phase {
                case .background: launcher.wentToBackground()
                case .active:
                    launcher.library?.player.send(.cameToFront)
                    launcher.library?.nowPlaying.cameToFront()
                    launcher.library?.work?.pause(false)
                    launcher.library?.sync?.automatic?.cameToFront()
                default: break
                }
            }
            // The system has loaded files of a model, and started the app for them.
            .backgroundTask(.urlSession(ModelsModel.session)) { await launcher.models().1.waitForDelivery() }
        #endif
        #if os(macOS)
            Settings {
                if let library = launcher.library, let models = library.models {
                    SettingsScreen(models: models, player: library.player, sync: library.sync).frame(width: 480, height: 560)
                        .preferredColorScheme(appearance.scheme)
                }
            }
        #endif
    }
}

#if os(macOS)
    private final class Delegate: NSObject, NSApplicationDelegate {
        private var isLeaving = false

        func applicationDidBecomeActive(_: Notification) { Launcher.shared.library?.sync?.automatic?.cameToFront() }

        /// Waits until what the user did is stored and published, but not for anything that takes long.
        func applicationShouldTerminate(_ app: NSApplication) -> NSApplication.TerminateReply {
            guard let library = Launcher.shared.library, !isLeaving else { return .terminateNow }
            isLeaving = true
            library.work?.pause(true)
            library.sync?.automatic?.wentAway()
            let reply = { [weak self] in
                guard self?.isLeaving == true else { return }
                self?.isLeaving = false
                app.reply(toApplicationShouldTerminate: true)
            }
            Task {
                await library.leave(.quitting)
                await library.sync?.automatic?.publish()
                reply()
            }
            Task {
                try? await Task.sleep(for: .seconds(5))
                reply()
            }
            return .terminateLater
        }
    }
#endif

/// Opens the library once for the whole app: a second one in the same folder is refused.
@Observable
final class Launcher {
    enum State {
        case opening
        case open(LibraryModel)
        case failed(LibraryError)
    }

    static let shared = Launcher()

    private(set) var state = State.opening
    var library: LibraryModel? { if case .open(let library) = state { library } else { nil } }
    private var isWorking = false
    /// One for the process: the system knows its session by name.
    private var opening: Task<(KoroModels, ModelsModel), Never>?
    /// Files another app opened in Koro before the library was there.
    private var waiting: [URL] = []

    /// Unit tests never touch the user's library. UI tests can reopen the same private library after a relaunch.
    static let folder: URL = {
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil {
            return URL.temporaryDirectory.appending(path: "Library-\(UUID().uuidString)", directoryHint: .isDirectory)
        }
        return UserDefaults.standard.string(forKey: "libraryFolder").map { URL(filePath: $0, directoryHint: .isDirectory) }
            ?? URL.applicationSupportDirectory.appending(path: "Library", directoryHint: .isDirectory)
    }()

    /// The models that speak, each in a folder of its name. They do not go with the library: starting over keeps them. The
    /// interface tests have theirs elsewhere: `-modelsFolder PATH`.
    static let models =
        UserDefaults.standard.string(forKey: "modelsFolder").map { URL(filePath: $0, directoryHint: .isDirectory) }
        ?? folder.deletingLastPathComponent().appending(path: "Models", directoryHint: .isDirectory)

    /// The models do not need a library, and the system can start the app only to give it their files.
    func models() async -> (KoroModels, ModelsModel) {
        if let opening { return await opening.value }
        let folder = Self.models
        let isTest = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
        let task = Task {
            let (core, facts) = await blocking {
                // Without the folder nothing can be loaded, and the user is told of it then. The library opens all the same.
                try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                // They can be loaded again.
                var (url, values) = (folder, URLResourceValues())
                values.isExcludedFromBackup = true
                try? url.setResourceValues(values)
                let core = KoroModels(folder: folder.path(percentEncoded: false))
                return (core, ModelsModel.Facts(core))
            }
            return (core, ModelsModel(core, facts, folder: folder, inBackground: !isTest))
        }
        opening = task
        return await task.value
    }

    /// The app opens it and not a window: the system can start the app without one.
    private init() { Task { await open() } }

    #if os(iOS)
        private static let background: (any BackgroundTime)? = BackgroundTask("Preparing speech")
        private static let syncing: (any BackgroundTime)? = BackgroundTask("Syncing")
    #else
        private static let background: (any BackgroundTime)? = nil
        private static let syncing: (any BackgroundTime)? = nil
    #endif

    #if os(iOS)
        /// The system lets the app store where the user is, and publish it, before it stops it.
        func wentToBackground() {
            guard let library else { return }
            library.work?.pause(true)
            library.sync?.automatic?.wentAway()
            let app = UIApplication.shared
            var time = UIBackgroundTaskIdentifier.invalid
            let done: @MainActor @Sendable () -> Void = {
                app.endBackgroundTask(time)
                time = .invalid
            }
            time = app.beginBackgroundTask(expirationHandler: done)
            Task {
                await library.leave(.wentToBackground)
                await library.sync?.automatic?.publish()
                if time != .invalid { done() }
            }
        }
    #endif

    /// After a failure it can be called again. `startingOver` replaces the library by an empty one.
    func open(startingOver: Bool = false) async {
        if case .open = state { return }
        guard !isWorking else { return }
        isWorking = true
        defer { isWorking = false }
        let path = Self.folder.path(percentEncoded: false)
        let (modelCore, models) = await self.models()
        do {
            let (core, player, work) = try await blocking {
                let core = try startingOver ? KoroLibrary.startOver(folder: path) : KoroLibrary.open(folder: path)
                return (core, KoroPlayer(library: core, models: modelCore), KoroWork(library: core, models: modelCore))
            }
            let making = WorkModel(work, folder: Self.folder)
            #if os(iOS)
                // The system can start the app only to give it the files of a model.
                if UIApplication.shared.applicationState == .background { making.pause(true) }
            #endif
            let library = LibraryModel(
                core, player: player, models: models, work: making, sound: SystemSound(player),
                lockScreen: SystemLockScreen(), background: Self.background,
                sync: Self.sync(core))
            state = .open(library)
            #if os(iOS)
                let isInFront = UIApplication.shared.applicationState != .background
            #else
                let isInFront = true
            #endif
            if isInFront { library.sync?.automatic?.cameToFront() }
            for file in waiting { library.importBook(file) }
            waiting = []
        } catch let error as LibraryError {
            state = .failed(error)
        } catch {
            state = .failed(.Failed(reason: error.localizedDescription))
        }
    }

    /// The folder it shares is that of the user's own library: one that a test or a trial made must not get into it by itself.
    private static func sync(_ core: KoroLibrary) -> SyncModel? {
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil { return nil }
        let isTheUsers = UserDefaults.standard.string(forKey: "libraryFolder") == nil
        return SyncModel(KoroSync(library: core), background: syncing, schedule: isTheUsers ? KoroSyncSchedule() : nil)
    }

    func open(file: URL) {
        if case .open(let library) = state { library.importBook(file) } else { waiting.append(file) }
    }
}

/// The library could not be opened. It is replaced only when it has another format and the user agrees.
private struct NotOpened: View {
    let error: LibraryError
    let launcher: Launcher
    @State private var asks = false

    var body: some View {
        ContentUnavailableView {
            Label("The library cannot be opened", systemImage: "exclamationmark.triangle")
        } description: {
            Text(error.text)
        } actions: {
            Button("Try Again") { Task { await launcher.open() } }.buttonStyle(.borderedProminent)
                .tint(Color(KoroTheme.buttonFill))
                .foregroundStyle(.white)
            if case .OtherFormat = error { Button("Start Over…") { asks = true } }
        }
        .koroActionText()
        .alert("Delete the library and start over?", isPresented: $asks) {
            Button("Cancel", role: .cancel) {}
            Button("Delete Everything", role: .destructive) { Task { await launcher.open(startingOver: true) } }
        } message: {
            Text("All books, entries, notes and audio of the library on this device will be deleted.")
        }
    }
}

/// Runs a call of the core, which blocks its thread, away from the main thread and from Swift's own few.
nonisolated func blocking<T: Sendable>(
    on queue: DispatchQueue = .global(qos: .userInitiated), _ work: @escaping @Sendable () throws -> T
) async throws -> T {
    try await withCheckedThrowingContinuation { continuation in
        queue.async { continuation.resume(with: Result { try work() }) }
    }
}

nonisolated func blocking<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
    await withCheckedContinuation { continuation in
        DispatchQueue.global(qos: .userInitiated).async { continuation.resume(returning: work()) }
    }
}

extension Error {
    /// What went wrong, for the user. The core's errors have a text of their own, which Foundation does not know of: it would
    /// give the name of the case.
    nonisolated var text: String {
        if case .NoSpace(let needed) = self as? LibraryError {
            return String(localized: "Not enough space: \(Int64(clamping: needed).formatted(.byteCount(style: .file))) are needed")
        }
        let ofTheCore = (self as? LibraryError)?.description ?? (self as? ModelsError)?.text ?? (self as? SyncError)?.text
        guard let text = ofTheCore, let first = text.first else { return localizedDescription }
        return first.uppercased() + text.dropFirst()
    }
}

extension ModelsError {
    nonisolated fileprivate var text: String {
        switch self {
        case .NoSpace(let needed): "\(Int64(clamping: needed).formatted(.byteCount(style: .file))) of free space are needed."
        case .Damaged: "A file arrived damaged. Try again."
        case .InUse: "Somebody listens to it. Stop the speech first."
        case .Failed(let reason): reason
        }
    }
}
