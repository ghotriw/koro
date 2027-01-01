import Foundation
import KoroBindings

/// Runs the syncs nobody asked for. The core says when one is due; here is what it is told of, and the clock.
final class AutomaticSync {
    /// Set while the app is left: what is here is published, and downloads are left for later.
    let hurries = Flag()

    private let schedule: any KoroSyncScheduleProtocol
    private weak let sync: SyncModel?
    private let pause: Duration
    /// The user opened the app. The system can start it without them, for a model that was downloaded, and then nothing is synced.
    private var isOpened = false
    private var timer: Task<Void, Never>?
    private var looking: Task<Void, Never>?
    private var watcher: FolderWatcher?
    var isWatching: Bool { watcher != nil }
    private var polling: Task<Void, Never>?

    /// `pause`: what the system tells of comes in many pieces, which are looked at together.
    init(_ schedule: any KoroSyncScheduleProtocol, of sync: SyncModel, pause: Duration = .seconds(1)) {
        (self.schedule, self.sync, self.pause) = (schedule, sync, pause)
        // The system does not tell of every change.
        polling = Task { [weak self] in
            while (try? await Task.sleep(for: .seconds(60))) != nil {
                guard let self else { return }
                look()
                self.sync?.freeCopiesLeft()
            }
        }
    }

    isolated deinit { for task in [timer, looking, polling] { task?.cancel() } }

    func cameToFront() {
        hurries.set(false)
        schedule.tell(event: isOpened ? .returned : .wanted)
        isOpened = true
        Task {
            // The folder can have been moved meanwhile.
            await sync?.open()
            reschedule()
            look()
        }
    }

    /// The app is left. At once, before anything is waited for: other processes that touch the folder would wait for a suspended app, and the
    /// user can be back soon.
    func wentAway() {
        hurries.set(true)
        watcher = nil
    }

    /// After `wentAway`: returns when what was not published yet is, or cannot be now. Ending it at any point does no harm.
    func publish() async {
        guard hurries.isSet, let sync, sync.isConnected, sync.syncsAutomatically else { return }
        // The one that runs may publish it all.
        await sync.settle()
        if hurries.isSet, schedule.hasUnpublished() { await sync.sync() }
    }

    func libraryChanged(_ changes: Changes) {
        // What came from another device is published by the sync that brought it. Jobs are of this device alone.
        let touched = [changes.folders, changes.folderPlaces, changes.entries, changes.places, changes.notes]
        if !changes.areMerged, touched.contains(where: { !$0.isEmpty }) { tell(.libraryChanged) }
    }

    func tell(_ event: SyncEvent) {
        schedule.tell(event: event)
        reschedule()
        guard case .ended = event else { return }
        // Somebody can have published meanwhile.
        look()
    }

    /// Also when what keeps a sync from running has ended, or the folder is another one or none.
    func reschedule() {
        watch()
        timer?.cancel()
        timer = nil
        guard isOpened, sync?.canSyncByItself == true, let due = schedule.due() else { return }
        timer = Task { [weak self] in
            guard (try? await Task.sleep(for: .seconds(due))) != nil, let self else { return }
            timer = nil
            await sync?.sync()
        }
    }

    private func watch() {
        guard isOpened, !hurries.isSet, let sync, sync.syncsAutomatically, let folder = sync.folder else {
            watcher = nil
            return
        }
        guard watcher?.folder !== folder else { return }
        watcher = FolderWatcher(folder) { [weak self] in Task { @MainActor in self?.look() } }
    }

    /// Looks whether another device published. The system also tells of this device's own files and of every step of a transfer, so what it
    /// tells of is only a reason to look.
    private func look() {
        guard isOpened, looking == nil, sync?.canSyncByItself == true else { return }
        looking = Task { [weak self, pause] in
            try? await Task.sleep(for: pause)
            let hasNews = await self?.sync?.hasNews() ?? false
            guard let self, !Task.isCancelled else { return }
            looking = nil
            // A sync that began meanwhile looks again when it ends.
            if hasNews, sync?.isSyncing == false { tell(.folderChanged) }
        }
    }
}

/// Tells of changes to what the devices say in the folder, while it lives.
private final class FolderWatcher {
    let folder: OpenFolder
    private let presenter: Presenter

    init(_ folder: OpenFolder, changed: @escaping @Sendable () -> Void) {
        self.folder = folder
        presenter = Presenter(folder.url, changed: changed)
        NSFileCoordinator.addFilePresenter(presenter)
    }

    isolated deinit { NSFileCoordinator.removeFilePresenter(presenter) }

    private nonisolated final class Presenter: NSObject, NSFilePresenter, Sendable {
        let presentedItemURL: URL?
        let presentedItemOperationQueue = OperationQueue()
        private let changed: @Sendable () -> Void

        init(_ url: URL, changed: @escaping @Sendable () -> Void) {
            (presentedItemURL, self.changed) = (url, changed)
            presentedItemOperationQueue.maxConcurrentOperationCount = 1
        }

        private func changed(at url: URL) { if url.pathComponents.contains("devices") { changed() } }

        func presentedItemDidChange() { changed() }
        func presentedSubitemDidAppear(at url: URL) { changed(at: url) }
        func presentedSubitemDidChange(at url: URL) { changed(at: url) }
    }
}
