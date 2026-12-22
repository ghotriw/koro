import Foundation
import SwiftData
import SwiftUI
import Synchronization

/// Runs the syncs nobody asked for: at launch, on return to the app, after changes here, after changes in the folder, and
/// again after a run that did not bring everything. The user's own syncs go through the same controller, so one runs at
/// a time, and count here as well.
final class AutomaticSync {
    private let controller: FolderSyncController
    private var schedule: SyncSchedule
    private var context: ModelContext?
    private var saveObserver: (any NSObjectProtocol)?
    private var timer: Task<Void, Never>?
    private var polling: Task<Void, Never>?
    private var looking: Task<Void, Never>?
    private var watcher: FolderWatcher?
    /// The other devices' manifests as the last run found them.
    private var seen: SyncFolder.Stamp?
    #if os(iOS)
        // The system can launch the app in the background, for a finished download: nothing runs until it is opened.
        private var isInBackground = true
        private var wasActive = false
    #else
        private var isInBackground = false
        private var wasActive = true
    #endif

    init(controller: FolderSyncController, timing: SyncSchedule.Timing = .init()) {
        self.controller = controller
        schedule = SyncSchedule(timing: timing)
    }

    isolated deinit { stop() }

    // MARK: - Lifecycle

    /// The library is open.
    func start(_ context: ModelContext) {
        stop()
        self.context = context
        controller.onEvent = { [weak self] in self?.handle($0) }
        ItemsInUse.shared.didRelease = { [weak self] in
            self?.schedule.request(at: .now)
            self?.reschedule()
        }
        let container = context.container
        saveObserver = NotificationCenter.default.addObserver(forName: ModelContext.didSave, object: nil, queue: nil) {
            [weak self] note in
            // Also contexts of their own, such as an import's. A sync's own saves are published by that sync.
            guard (note.object as? ModelContext)?.container === container, !OwnSave.isRunning else { return }
            // At once if possible: leaving the app saves the place, and asks right after that what is not published.
            if Thread.isMainThread {
                MainActor.assumeIsolated { self?.libraryChanged() }
            } else {
                Task { @MainActor in self?.libraryChanged() }
            }
        }
        polling = Task { [weak self, interval = schedule.timing.interval] in
            while (try? await Task.sleep(for: interval)) != nil { self?.look() }
        }
        schedule.request(at: .now)
        if wasActive {
            controller.open()
            watch()
            reschedule()
        }
    }

    /// The library is about to go.
    func stop() {
        for task in [timer, polling, looking] { task?.cancel() }
        (timer, polling, looking) = (nil, nil, nil)
        if let saveObserver { NotificationCenter.default.removeObserver(saveObserver) }
        saveObserver = nil
        if context != nil {
            controller.onEvent = nil
            ItemsInUse.shared.didRelease = nil
        }
        context = nil
        watcher = nil
        seen = nil
    }

    func sceneDidChange(to phase: ScenePhase) {
        guard context != nil else { return }
        switch phase {
        case .active:
            isInBackground = false
            wasActive = true
            controller.open()
            watch()
            // A sync in the background is cut short, or leaves downloads for later.
            schedule.resume(at: .now)
            reschedule()
            look()
        case .background:
            #if os(iOS)
                isInBackground = true
                // Other processes that touch the folder would wait for a suspended app.
                watcher = nil
                if schedule.hasChanges {
                    schedule.request(at: .now)
                    reschedule()
                }
            #endif
        default: break
        }
    }

    /// The app is about to quit: publishes what is not published yet. Nil when there is nothing to wait for. Ending it
    /// at any point does no harm.
    func finish() -> Task<Void, Never>? {
        guard let context, controller.syncsAutomatically, controller.isConnected,
            schedule.hasChanges || controller.isSyncing
        else { return nil }
        return Task {
            await controller.task?.value
            guard schedule.hasChanges else { return }
            await controller.sync(context, patience: .seconds(1))?.value
        }
    }

    // MARK: - What happens

    private func libraryChanged() {
        schedule.libraryChanged(at: .now)
        reschedule()
    }

    private func handle(_ event: FolderSyncController.Event) {
        switch event {
        case .connected:
            seen = nil
            watch()
            schedule.request(at: .now)
        case .disconnected:
            watcher = nil
            seen = nil
        case .settingsChanged:
            schedule.request(at: .now)
        case .began:
            schedule.began()
        case .ended(let end, let stamp):
            if let stamp { seen = stamp }
            schedule.ended(end, at: .now)
            // What was published meanwhile. After a failure the retry looks.
            if stamp != nil { look() }
        }
        reschedule()
    }

    private func watch() {
        guard !isInBackground, let folder = controller.folder else { return }
        if watcher?.root == folder.root { return }
        watcher = FolderWatcher(root: folder.root) { [weak self] in
            Task { @MainActor in self?.look() }
        }
    }

    /// Looks whether another device published since the last run. The system also tells of this device's own files and of
    /// every step of a transfer, so what it tells of is only a reason to look, once for many.
    private func look() {
        guard wasActive, controller.syncsAutomatically, looking == nil, !controller.isSyncing,
            let folder = controller.folder
        else {
            return
        }
        let id = controller.deviceID
        looking = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1))
            let stamp = await folder.stamp(except: id)
            guard let self, !Task.isCancelled else { return }
            looking = nil
            guard !controller.isSyncing, let stamp, stamp != seen else { return }
            schedule.folderChanged(at: .now)
            reschedule()
        }
    }

    // MARK: - Running

    private func reschedule() {
        timer?.cancel()
        timer = nil
        // The end of a sync comes back here.
        guard wasActive, context != nil, controller.syncsAutomatically, controller.isConnected, !controller.isSyncing,
            let due = schedule.due
        else { return }
        timer = Task { [weak self] in
            guard (try? await Task.sleep(until: due, clock: .continuous)) != nil else { return }
            self?.run()
        }
    }

    private func run() {
        guard let context else { return }
        timer = nil
        // In the background there is little time: what is here is published, and downloads are left for later.
        if controller.sync(context, patience: isInBackground ? .seconds(3) : nil) == nil, !controller.isSyncing {
            guard controller.folder != nil else { return }
            // The user is choosing a folder.
            timer = Task { [weak self] in
                guard (try? await Task.sleep(for: .seconds(5))) != nil else { return }
                self?.reschedule()
            }
        }
    }
}

/// Marks the saves a sync makes itself. They run on the main thread from start to end, so nothing else saves meanwhile
/// there.
nonisolated enum OwnSave {
    private static let running = Atomic(false)

    static var isRunning: Bool { Thread.isMainThread && running.load(ordering: .relaxed) }

    @MainActor
    static func perform(_ save: () throws -> Void) rethrows {
        running.store(true, ordering: .relaxed)
        defer { running.store(false, ordering: .relaxed) }
        try save()
    }
}

/// Tells of changes to the devices' manifests in the folder, this device's included, while it lives.
nonisolated private final class FolderWatcher {
    let root: URL
    private let presenter: Presenter

    init(root: URL, changed: @escaping @Sendable () -> Void) {
        self.root = root
        presenter = Presenter(root: root, changed: changed)
        NSFileCoordinator.addFilePresenter(presenter)
    }

    deinit { NSFileCoordinator.removeFilePresenter(presenter) }

    private final class Presenter: NSObject, NSFilePresenter, Sendable {
        let presentedItemURL: URL?
        let presentedItemOperationQueue = OperationQueue()
        private let changed: @Sendable () -> Void

        init(root: URL, changed: @escaping @Sendable () -> Void) {
            presentedItemURL = root
            self.changed = changed
            presentedItemOperationQueue.maxConcurrentOperationCount = 1
        }

        private func changed(at url: URL) {
            if url.pathComponents.contains("devices") { changed() }
        }

        func presentedItemDidChange() { changed() }
        func presentedSubitemDidAppear(at url: URL) { changed(at: url) }
        func presentedSubitemDidChange(at url: URL) { changed(at: url) }
        func presentedSubitem(at url: URL, didGain version: NSFileVersion) { changed(at: url) }
    }
}
