import KoroBindings
import SwiftUI
import Synchronization

/// The library for the screens. All they show are copies; after a change they ask again (`revision`).
@Observable
final class LibraryModel {
    struct Import: Equatable {
        var step: String
        var share: Double
    }

    /// Every folder, each before what is in it, in the order they are shown.
    private(set) var folders: [Folder] = []
    private(set) var isLoaded = false
    /// Why the folders could not be read at all.
    private(set) var failure: String?
    /// These grow with a change, and a screen asks again for what it shows of it. The place of the user is saved all the time,
    /// so a screen that does not show it must not look at `revision`.
    private(set) var revision = 0
    /// Entries were added, moved or deleted, or have another title or text.
    private(set) var entryRevision = 0
    /// There are other notes, or they have other places.
    private(set) var noteRevision = 0
    private(set) var importing: Import?
    /// What plays.
    let player: PlayerModel
    /// What speaks; none in tests.
    let models: ModelsModel?
    /// What makes audio; none in most tests.
    let work: WorkModel?
    /// What shares it with other devices; none in most tests.
    let sync: SyncModel?
    /// What the lock screen shows of it.
    let nowPlaying: NowPlayingPublisher

    /// The open windows. The one the user turned to last is at the end.
    @ObservationIgnored private var windows: [WindowModel] = []
    /// What there was no window to say it in.
    @ObservationIgnored private var unsaid: String?
    @ObservationIgnored private let core: any KoroLibraryProtocol
    /// One change at a time, in the order they were asked for: of two places the later one stays.
    @ObservationIgnored private let changes = DispatchQueue(label: "ghotriw.Koro.changes", qos: .userInitiated)
    @ObservationIgnored private let isCancelled = Flag()
    @ObservationIgnored private var isRefreshing = false
    @ObservationIgnored private var isStale = false
    /// How many lists of folders are on the screen, and whether only places have changed since the folders were read. A
    /// place is saved all the time while a text is open, and then nobody sees a list.
    @ObservationIgnored private var lists = 0
    @ObservationIgnored private var hasOldPlaces = false
    /// The notes of the player are about to be stored.
    @ObservationIgnored private let isStoring = Flag()
    @ObservationIgnored private let storage: any KoroPlayerProtocol

    init(
        _ core: any KoroLibraryProtocol, player: any KoroPlayerProtocol, models: ModelsModel? = nil, work: WorkModel? = nil,
        sound: any SoundOutput,
        lockScreen: (any LockScreen)? = nil, background: (any BackgroundTime)? = nil, sync: SyncModel? = nil
    ) {
        self.core = core
        storage = player
        self.models = models
        self.work = work
        self.sync = sync
        self.player = PlayerModel(player, sound: sound, background: background)
        nowPlaying = NowPlayingPublisher(lockScreen)
        self.player.store = { [weak self] in self?.store() }
        self.player.told = { [weak self] shown in self?.nowPlaying.show(shown, folder: self?.folder(shown.folder)) }
        models?.enginesChanged = { [weak self] in
            self?.player.send(.enginesChanged($0))
            self?.work?.changed()
        }
        self.player.wantsFile = { [weak self] in self?.alignToListen($0) }
        self.player.speechEnded = { [weak work] in work?.wake() }
        sync?.stores = { [weak self] in await self?.storeAll() }
        work?.failed = { [weak self] in self?.show($0) }
        nowPlaying.press = { [weak self] in self?.player.press($0, from: .system) }
        core.setObserver(observer: Observer(library: self))
        // Jobs of an earlier run.
        work?.wake()
        Task { await refresh() }
    }

    private func changed(_ changes: Changes) {
        if !changes.entries.isEmpty { entryRevision += 1 }
        if !changes.notes.isEmpty { noteRevision += 1 }
        revision += 1
        if !changes.jobs.isEmpty {
            work?.changed()
        } else if !changes.folders.isEmpty || !changes.entries.isEmpty {
            // Another voice of a book, or audio from elsewhere, can end what waits.
            work?.wake()
        }
        player.send(.libraryChanged(changes))
        sync?.automatic?.libraryChanged(changes)
        if !changes.folderPlaces.isEmpty { hasOldPlaces = true }
        if !changes.folders.isEmpty || hasOldPlaces && lists > 0 { Task { await refresh() } }
    }

    /// A list of folders came on the screen, or left it.
    func showsList(_ isShown: Bool) {
        lists += isShown ? 1 : -1
        if isShown, hasOldPlaces { Task { await refresh() } }
    }

    /// Reads the folders again. Changes that come meanwhile are read together, once more.
    func refresh() async {
        isStale = true
        guard !isRefreshing else { return }
        isRefreshing = true
        defer { isRefreshing = false }
        while isStale {
            isStale = false
            hasOldPlaces = false
            do {
                folders = try await ask { try $0.folders() }
                isLoaded = true
                nowPlaying.foldersChanged { folder($0) }
                failure = nil
            } catch {
                // What was read before stays; without anything the screen says why.
                if isLoaded { show(error.text) } else { failure = error.text }
            }
        }
    }

    func folder(_ id: String?) -> Folder? { folders.first { $0.id == id } }
    func folders(in parent: String?) -> [Folder] { folders.filter { $0.parent == parent } }

    // MARK: - Windows

    /// The user turned to this window, or it opened.
    func use(_ window: WindowModel) {
        close(window)
        windows.append(window)
        if let unsaid { window.problem = unsaid }
        unsaid = nil
    }

    func close(_ window: WindowModel) { windows.removeAll { $0 === window } }

    /// Says what went wrong in the window it was asked for in. Without one, or when it is closed by now, in the one the user
    /// turned to last.
    func show(_ problem: String, in window: WindowModel? = nil) {
        guard let place = windows.first(where: { $0 === window }) ?? windows.last else {
            unsaid = problem
            return
        }
        place.problem = problem
    }

    // MARK: - Calls

    /// Asks the core for something to show. It only reads: the core does not notice that a task is cancelled, and what comes
    /// for a cancelled one is out of date and dropped, also an error. A change must not go this way, as it is made all the same.
    func ask<T: Sendable>(_ work: @escaping @Sendable (any KoroLibraryProtocol) throws -> T) async throws -> T {
        do {
            let found = try await blocking { [core] in try work(core) }
            try Task.checkCancellation()
            return found
        } catch {
            try Task.checkCancellation()
            throw error
        }
    }

    /// As `ask`, for something that can be gone: none when it was deleted. Any other failure is an error, and says nothing
    /// about whether it is there.
    func find<T: Sendable>(_ work: @escaping @Sendable (any KoroLibraryProtocol) throws -> T) async throws -> T? {
        do {
            return try await ask(work)
        } catch LibraryError.EntryDeleted, LibraryError.FolderDeleted, LibraryError.NoteDeleted {
            return nil
        }
    }

    /// Runs `work` after the changes asked for before. Its result comes also when the task was cancelled.
    func inOrder<T: Sendable>(_ work: @escaping @Sendable (any KoroLibraryProtocol) throws -> T) async throws -> T {
        try await blocking(on: changes) { [core] in try work(core) }
    }

    /// As `inOrder`, also after what the user did in the player and in other texts: for a text that is opened.
    func inOrderWithPlayer<T: Sendable>(_ work: @escaping @Sendable (any KoroLibraryProtocol) throws -> T) async throws -> T {
        player.tellPlaces()
        await player.settle()
        return try await inOrder(work)
    }

    /// Stores where the user is, with the changes. The core says once why it fails, and keeps the places.
    private func store() {
        guard !isStoring.isSet else { return }
        isStoring.set(true)
        changes.async { [storage, isStoring] in
            // Before it: what is noted from now on may come too late for this one.
            isStoring.set(false)
            do { try storage.store() } catch { Task { @MainActor in self.show(error.text) } }
        }
    }

    /// The app is about to be stopped: returns when all that the user did is stored.
    func leave(_ event: PlayerEvent) async { await storeAll(after: event) }

    private func storeAll(after event: PlayerEvent? = nil) async {
        player.tellPlaces()
        if let event { player.send(event) }
        await player.settle()
        store()
        try? await inOrder { _ in }
    }

    /// Makes a change that outlives the screen that asked for it, and shows in `window` why it failed.
    func change(in window: WindowModel?, _ work: @escaping @Sendable (any KoroLibraryProtocol) throws -> Void) {
        // Put into the queue here and now, so that the order is that of the calls.
        changes.async { [core] in
            let result = Result { try work(core) }
            Task { @MainActor in
                guard case .failure(let error) = result else { return }
                self.show(error.text, in: window)
            }
        }
    }

    /// As `change`, for the jobs that make audio: after the voice the user chose before, and one after the other.
    func changeJobs(in window: WindowModel? = nil, _ change: @escaping @Sendable (any KoroWorkProtocol) throws -> Void) {
        guard let work else { return }
        self.change(in: window) { _ in try work.now(change) }
    }

    /// Says whether `work` was done; if not, shows why in `window`.
    @discardableResult
    func attempt(in window: WindowModel?, _ work: () async throws -> Void) async -> Bool {
        do {
            try await work()
            return true
        } catch is CancellationError {
        } catch LibraryError.Cancelled {
        } catch CocoaError.userCancelled {
        } catch {
            show(error.text, in: window)
        }
        return false
    }

    /// The one that plays keeps its audio.
    func canRemoveAudio(of audio: ChapterAudio) -> Bool { audio.canRemoveAudio && audio.entry.id != playing }

    /// What the user was asked about. The entry that plays by now keeps its own.
    func removeAudio(_ agreed: [AgreedAudio]) {
        changeJobs { [playing = self.playing] in _ = try $0.removeAudio(agreed: agreed, playing: playing) }
    }

    private var playing: String? { player.held.isWanted ? player.held.entry : nil }

    /// The entry gets this recording to be aligned, in place of one chosen before.
    func chooseRecording(_ file: URL, for entry: String, tempo: Double) async throws {
        // The user can have pressed Play before or meanwhile.
        defer { if player.held.awaitedFile == entry { alignToListen(entry) } }
        try await work?.chooseFile(file, for: entry, format: RecordingSettings.format(tempo: tempo))
    }

    /// What is still copied takes the place of the file there is now, so it is waited for.
    private func alignToListen(_ entry: String) {
        guard work?.copying.contains(entry) == false else { return }
        changeJobs { try $0.alignToListen(entry: entry) }
    }

    // MARK: - Files

    /// Imports a book. One at a time: another one meanwhile is refused with a message. Without a window
    /// another app opened the file.
    @discardableResult
    func importBook(_ file: URL, into parent: String? = nil, in window: WindowModel? = nil) -> Task<Void, Never>? {
        guard importing == nil else {
            show("Another book is being imported. Try again when it is done.", in: window)
            return nil
        }
        importing = Import(step: "Copying", share: 0)
        isCancelled.set(false)
        // It keeps the voice the app has now.
        let voice = player.voice
        return Task {
            await attempt(in: window) {
                let listener = Listener(library: self, isCancelled: isCancelled)
                let outcome = try await blocking { [core, isCancelled] in
                    try FileAccess.reading(file, isCancelled: isCancelled) { there in
                        let path = there.path(percentEncoded: false)
                        let request = ImportRequest(file: path, fileName: file.lastPathComponent, parent: parent, speech: voice)
                        return try core.importBook(request: request, listener: listener)
                    }
                }
                if !outcome.losses.isEmpty {
                    let some = outcome.losses.prefix(8).joined(separator: ", ")
                    let more = outcome.losses.count > 8 ? " and more" : ""
                    show("“\(outcome.title)” is imported. Shown more simply or left out: \(some)\(more).", in: window)
                }
            }
            Self.discardInboxCopy(file)
            importing = nil
        }
    }

    func cancelImport() { isCancelled.set(true) }

    /// iOS puts a copy of a file opened from another app into Documents/Inbox, which only the app can delete.
    private static func discardInboxCopy(_ file: URL) {
        let inbox = URL.documentsDirectory.appending(path: "Inbox").resolvingSymlinksInPath().path
        guard file.deletingLastPathComponent().resolvingSymlinksInPath().path == inbox else { return }
        try? FileManager.default.removeItem(at: file)
    }

    func addTextFiles(_ files: [URL], to folder: String, in window: WindowModel) {
        Task {
            await attempt(in: window) {
                // Read before it is their turn: one that iCloud has to bring must not hold up other changes.
                let copies = await blocking {
                    files.map { file in
                        Result {
                            let copy = URL.temporaryDirectory.appending(path: UUID().uuidString)
                            try FileAccess.reading(file, longest: FileAccess.short) {
                                // A folder that was dropped here would be copied with all that is in it.
                                guard try $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
                                    throw LibraryError.Failed(reason: String(localized: "it is no text file"))
                                }
                                try FileManager.default.copyItem(at: $0, to: copy)
                            }
                            return copy
                        }
                    }
                }
                let failed = try await inOrder { core in
                    zip(files, copies).compactMap { file, copy -> String? in
                        do {
                            let copy = try copy.get()
                            defer { try? FileManager.default.removeItem(at: copy) }
                            _ = try core.addTextFile(folder: folder, file: copy.path(percentEncoded: false), name: file.lastPathComponent)
                            return nil
                        } catch {
                            return "\(file.lastPathComponent): \(error.text)"
                        }
                    }
                }
                if !failed.isEmpty { show("Not added:\n" + failed.joined(separator: "\n"), in: window) }
            }
        }
    }

    // MARK: - What the core calls

    private nonisolated final class Observer: LibraryObserver, @unchecked Sendable {
        /// The core keeps the observer, and the library keeps the core.
        weak let library: LibraryModel?
        init(library: LibraryModel) { self.library = library }

        func changed(changes: Changes) {
            Task { @MainActor [library] in library?.changed(changes) }
        }
    }

    private nonisolated final class Listener: ImportListener {
        let library: LibraryModel
        let isCancelled: Flag

        init(library: LibraryModel, isCancelled: Flag) {
            self.library = library
            self.isCancelled = isCancelled
        }

        func progress(step: ImportStep, share: Double) -> Bool {
            let text =
                switch step {
                case .copying: "Copying"
                case .reading: "Reading the book"
                case .savingImages: "Saving images"
                case .saving: "Saving"
                }
            Task { @MainActor [library] in
                if library.importing != nil { library.importing = Import(step: text, share: share) }
            }
            return !isCancelled.isSet
        }

        func cover(image: String) -> Data? { Images.cover(of: URL(filePath: image), book: true) }
    }
}

/// A switch that any thread can read.
nonisolated final class Flag: Sendable {
    private let value = Mutex(false)
    var isSet: Bool { value.withLock { $0 } }
    func set(_ value: Bool) { self.value.withLock { $0 = value } }
}

extension Folder: @retroactive Identifiable {}
extension Entry: @retroactive Identifiable {}
extension EntryNote: @retroactive Identifiable {}

extension Entry {
    var isReadOnly: Bool { kind == .document }
    var created: Date { Date(milliseconds: createdAt) }
}

extension Date {
    nonisolated init(milliseconds: Int64) { self.init(timeIntervalSince1970: Double(milliseconds) / 1000) }
}
