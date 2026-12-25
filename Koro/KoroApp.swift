//
//  KoroApp.swift
//  Koro
//
//  Created by Andrii Honcharov on 12.05.2026.
//

import KoroLibrary
import KoroModels
import SwiftData
import SwiftUI

@main
struct KoroApp: App {
    #if os(iOS)
        @UIApplicationDelegateAdaptor(KoroAppDelegate.self) private var appDelegate
    #else
        @NSApplicationDelegateAdaptor(KoroAppDelegate.self) private var appDelegate
    #endif

    @State private var library: LibraryLauncher

    init() {
        let place = LibraryPlace.current
        let files = place.files
        LibraryFiles.use(files)
        // What an earlier run was making or sharing when it ended. The tests may run beside the app.
        if !place.isOfTests { ScratchFolder.removeAll() }
        let activity = LibraryActivity()
        let itemsInUse = ItemsInUse()
        let folderSync = FolderSyncController(
            access: SyncFolderAccess(defaults: place.defaults), deviceID: { DeviceIdentity.id },
            defaults: place.defaults, activity: activity, itemsInUse: itemsInUse)
        let store = LibraryStore(url: place.store, files: files)
        let library = LibraryLauncher(
            store: store, defaults: place.defaults, activity: activity, itemsInUse: itemsInUse, folderSync: folderSync)
        _library = State(initialValue: library)
        #if os(iOS)
            // Copies of opened files that an earlier run had no time to use. The one this launch was asked to open is
            // among them, and is only known once there is a scene.
            let copies = OpenedFile.copies()
            if !copies.isEmpty {
                Task {
                    try? await Task.sleep(for: .seconds(30))
                    OpenedFile.discard(copies, except: library.receivedFiles)
                }
            }
        #endif

        // Picks up model downloads the system kept running.
        _ = ModelStore.shared

        #if os(iOS)
            // Category only; the session is activated lazily on first Play (see AudioSessionController).
            AudioSessionController.shared.configure()
        #endif
        #if DEBUG
            // For debugging on the Mac and in the simulator.
            print("📂 DATA PATH: \(files.documents.path)")
            print("🗄️ DATABASE: \(place.store.path)")
        #endif
    }

    /// One window on every platform: the app has one library and one player, so a second window would only
    /// show the same things again. On Mac the app quits when it is closed; on iPad `Info.plist` turns off
    /// multiple scenes.
    var body: some Scene {
        #if os(macOS)
            Window("Koro", id: "library") {
                LibraryRootView(library: library)
                    .onAppear { appDelegate.library = library }
                    .frame(minWidth: 620, minHeight: 480)
                    .formStyle(.grouped)
            }
        #else
            WindowGroup {
                LibraryRootView(library: library)
                    .onOpenURL { library.open([$0]) }
            }
        #endif
    }
}

/// Where the library of this run is.
private struct LibraryPlace {
    let files: LibraryFiles
    let store: URL
    /// Hold the connection to the sync folder and the entry that played last.
    let defaults: UserDefaults
    var isOfTests = false

    static var current: LibraryPlace {
        #if DEBUG
            if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil { return ofTests }
        #endif
        return LibraryPlace(
            files: LibraryFiles(
                documents: .documentsDirectory, books: .applicationSupportDirectory.appending(path: "Books")),
            // Where SwiftData keeps a store by default.
            store: ModelConfiguration(schema: Schema(LibrarySchema.models)).url, defaults: .standard)
    }

    #if DEBUG
        /// Tests run inside the app: it starts with an empty library of its own and is connected to no folder, so that they
        /// neither see nor change the developer's.
        private static var ofTests: LibraryPlace {
            let suite = "koro.tests"
            guard let root = try? ScratchFolder.make(), let defaults = UserDefaults(suiteName: suite) else {
                fatalError("No place for the library of the tests")
            }
            defaults.removePersistentDomain(forName: suite)
            let files = LibraryFiles(documents: root.appending(path: "Documents"), books: root.appending(path: "Books"))
            do {
                try FileManager.default.createDirectory(at: files.documents, withIntermediateDirectories: true)
            } catch {
                fatalError("No place for the library of the tests: \(error)")
            }
            return LibraryPlace(
                files: files, store: root.appending(path: "default.store"), defaults: defaults, isOfTests: true)
        }
    #endif
}

/// Opens the store at launch. An incompatible store waits for the user's confirmation; a store that fails to open
/// is reported. Neither deletes anything by itself.
@MainActor
@Observable
final class LibraryLauncher {
    enum State {
        case ready(ModelContainer, PlaybackSession)
        case needsRecreation
        case failed(String)
        /// The library is being erased: no view holds the old container.
        case erasing
        /// Erasing failed part way. The library may be partly deleted.
        case eraseFailed(String)
    }

    private(set) var state: State
    /// Files that another app opened in Koro, until the library takes them.
    private(set) var openedFiles: [URL] = []
    /// All of them in this run.
    @ObservationIgnored private(set) var receivedFiles: [URL] = []
    private let store: LibraryStore
    private let defaults: UserDefaults
    private let publishesNowPlaying: Bool
    let activity: LibraryActivity
    let itemsInUse: ItemsInUse
    let folderSync: FolderSyncController?
    @ObservationIgnored private var automaticSync: AutomaticSync?

    /// - Parameters:
    ///   - defaults: hold the entry that played last. Another library must not use the same: it would forget the entry.
    ///   - activity: the work that erasing the library waits for; `folderSync` runs in it too.
    ///   - itemsInUse: what the screens show, which `folderSync` does not delete.
    ///   - folderSync: the sync to run while the library is open, and to disconnect when it is erased.
    init(
        store: LibraryStore, publishesNowPlaying: Bool = true, defaults: UserDefaults, activity: LibraryActivity,
        itemsInUse: ItemsInUse, folderSync: FolderSyncController? = nil
    ) {
        self.store = store
        self.defaults = defaults
        self.activity = activity
        self.itemsInUse = itemsInUse
        self.folderSync = folderSync
        automaticSync = folderSync.map { AutomaticSync(controller: $0) }
        self.publishesNowPlaying = publishesNowPlaying
        state = .failed("")
        BooksPerf.open("library.open")
        launch()
    }

    private func launch() {
        switch store.plan {
        case .askBeforeRecreating:
            state = .needsRecreation
        case .open, .createFresh:
            run { try store.open() }
        }
    }

    /// The user confirmed that the library is lost.
    func recreate() {
        run { try store.recreate() }
    }

    /// Erases the library of this device on the user's confirmation and opens a new empty one, without a relaunch.
    /// First everything that could write into the old library stops: playback, sync, and generation, alignment and
    /// imports in progress. Then the views let go of the old container, and the store and the library's files are
    /// deleted (never the downloaded models or the settings). A failure is shown, not hidden.
    @discardableResult
    func erase() -> Task<Void, Never>? {
        guard case .ready(_, let playback) = state else { return nil }
        playback.shutDown()
        AudioQueue.shared.shutDown()
        // An empty library must not be filled again from the folder, and erasing here deletes nothing elsewhere.
        automaticSync?.stop()
        folderSync?.disconnect()
        state = .erasing
        return Task { @MainActor in
            await activity.cancelAllAndWait()
            // Let the views that held the old container go before its files do.
            await Task.yield()
            ChapterDocumentCache.shared.removeAll()
            ProjectionCache.shared.removeAll()
            run(failure: { .eraseFailed($0) }) { try store.recreate() }
        }
    }

    /// Another app opened `files` in Koro.
    func open(_ files: [URL]) {
        openedFiles += files
        receivedFiles += files
    }

    func takeOpenedFiles() -> [URL] {
        defer { if !openedFiles.isEmpty { openedFiles = [] } }
        return openedFiles
    }

    func sceneDidChange(to phase: ScenePhase) {
        switch phase {
        case .active: automaticSync?.appDidBecomeActive()
        case .background: automaticSync?.appDidEnterBackground()
        default: break
        }
    }

    /// The app is about to quit: saves the place and publishes what is not published yet. Nil when nothing runs.
    func finish() -> Task<Void, Never>? {
        guard case .ready(_, let playback) = state else { return nil }
        playback.sceneDidChange(to: .background)
        return automaticSync?.finish()
    }

    private func run(
        failure: (String) -> State = { .failed($0) }, _ open: () throws -> ModelContainer
    ) {
        do {
            let container = try open()
            // Only now that the store has opened: finish the imports that committed and drop those that did not.
            // A failure here removes nothing and changes no book.
            _ = try? BookStorage(root: store.files.books).resolveStaging(in: container.mainContext)
            let playback = PlaybackSession(
                context: container.mainContext, publishesNowPlaying: publishesNowPlaying, defaults: defaults,
                queue: .shared,
                synthesize: { text, start, settings, stream in
                    try await TTSService.shared.stream(
                        text: text, from: start, voiceName: settings.voice, speed: settings.speed, to: stream)
                },
                syncObstacle: { [folderSync] in folderSync?.audioObstacle })
            playback.restoreLastEntry()
            AudioQueue.shared.configure(context: container.mainContext)
            AudioQueue.shared.sweepOrphanedCopies()
            SyncEngine.sweepUnnamedAudio(in: container.mainContext, directory: store.files.audio)
            AudioQueue.shared.resume()
            automaticSync?.start(container.mainContext)
            state = .ready(container, playback)
        } catch {
            state = failure(error.localizedDescription)
        }
    }
}

private struct LibraryRootView: View {
    let library: LibraryLauncher
    @State private var confirming = false

    var body: some View {
        switch library.state {
        case .ready(let container, let playback):
            ContentView()
                .environment(playback)
                .environment(library)
                .environment(library.activity)
                .environment(library.itemsInUse)
                .environment(library.folderSync)
                .modelContainer(container)
        case .erasing:
            VStack(spacing: 12) {
                ProgressView()
                Text("Erasing the library…")
                    .foregroundStyle(.secondary)
            }
            .padding(32)
        case .eraseFailed(let message):
            VStack(spacing: 12) {
                Image(systemName: "xmark.octagon")
                    .font(.largeTitle)
                    .foregroundStyle(.red)
                Text("The library could not be erased")
                    .font(.title2.bold())
                Text(message)
                    .multilineTextAlignment(.center)
                    .foregroundStyle(.secondary)
                Text(
                    "Part of the library may already be deleted, and Koro cannot open it. Quit and open Koro again; "
                        + "if that does not help, delete the library and start over. Downloaded voice models and "
                        + "settings were not touched."
                )
                .font(.footnote)
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
                recreateButton
            }
            .padding(32)
            .frame(maxWidth: 520)
            .confirmationDialog(
                "Delete the whole library?", isPresented: $confirming, titleVisibility: .visible
            ) {
                Button("Delete the Library", role: .destructive) { library.recreate() }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("The library's audio, covers and books are deleted too. This cannot be undone.")
            }
        case .needsRecreation:
            VStack(spacing: 16) {
                Image(systemName: "exclamationmark.triangle")
                    .font(.largeTitle)
                    .foregroundStyle(.orange)
                Text("The library must be recreated")
                    .font(.title2.bold())
                Text(
                    "This version of Koro cannot read the library on this device. "
                        + "Continuing deletes every folder, entry, note and reading position in the app, and the "
                        + "files of the library: audio, covers and imported books. Downloaded voice models stay. "
                        + "To return to the previous version, you need a backup made by that version before updating; "
                        + "this version cannot make one of the old library. "
                        + "If you need your library, quit now and reinstall the previous version."
                )
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
                recreateButton
            }
            .padding(32)
            .frame(maxWidth: 520)
            .confirmationDialog(
                "Delete the whole library?", isPresented: $confirming, titleVisibility: .visible
            ) {
                Button("Delete the Library", role: .destructive) { library.recreate() }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("The library's audio, covers and books are deleted too. This cannot be undone.")
            }
        case .failed(let message):
            VStack(spacing: 12) {
                Image(systemName: "xmark.octagon")
                    .font(.largeTitle)
                    .foregroundStyle(.red)
                Text("The library could not be opened")
                    .font(.title2.bold())
                Text(message)
                    .multilineTextAlignment(.center)
                    .foregroundStyle(.secondary)
                Text(
                    "Nothing was deleted. Quit and open Koro again. If this repeats and you have no backup, "
                        + "keep the app's data and report the error; starting over deletes the whole library."
                )
                .font(.footnote)
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
                recreateButton
            }
            .padding(32)
            .frame(maxWidth: 520)
            .confirmationDialog(
                "Delete the whole library?", isPresented: $confirming, titleVisibility: .visible
            ) {
                Button("Delete the Library", role: .destructive) { library.recreate() }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("The library's audio, covers and books are deleted too. This cannot be undone.")
            }
        }
    }

    private var recreateButton: some View {
        Button("Delete the Library and Start Over", role: .destructive) { confirming = true }
            .buttonStyle(.borderedProminent)
            .tint(.red)
    }
}
