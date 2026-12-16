import Foundation
import Observation

public enum ModelInstallState: Equatable, Sendable {
    case notInstalled(bytes: Int64)
    case downloading(completed: Int64, total: Int64, bytesPerSecond: Int64)
    case paused(completed: Int64, total: Int64)
    case verifying
    case installed(URL)
    case failed(ModelStoreError)
}

/// Downloads, verifies and removes model packs. One per app.
@MainActor @Observable
public final class ModelStore {
    public let packs: [ModelPack]
    private var states: [String: ModelInstallState] = [:]

    /// Set by the iOS app delegate; called once the background session has delivered its events.
    @ObservationIgnored public var backgroundEventsCompletion: (() -> Void)? {
        // The system may hand over its handler after the events have already arrived.
        didSet { completeBackgroundEvents() }
    }

    @ObservationIgnored private let files: ModelFiles
    @ObservationIgnored private var downloader: ModelDownloader!
    @ObservationIgnored private var adoption: Task<Void, Never>!
    /// Bumped by every install, cancel, failure and removal, so that late work is dropped.
    @ObservationIgnored private var generations: [String: Int] = [:]
    /// Packs the user cancelled: events still queued for them are dropped until the next install.
    /// Empty after a relaunch, so what a background session delivers then is accepted.
    @ObservationIgnored private var cancelled: Set<String> = []
    /// Bytes counted per file, checked files in full and running downloads as far as they got,
    /// and their sum per pack. Kept in memory so that progress events never touch the disk.
    @ObservationIgnored private var received: [String: [String: Int64]] = [:]
    @ObservationIgnored private var receivedTotals: [String: Int64] = [:]
    @ObservationIgnored private var meters: [String: DownloadSpeedMeter] = [:]
    @ObservationIgnored private(set) var verifying: Set<String> = []
    @ObservationIgnored private var sessionFinishedEvents = false

    public init(packs: [ModelPack], files: ModelFiles, configuration: URLSessionConfiguration) {
        self.packs = packs
        self.files = files
        files.removeStale(current: packs)
        for pack in packs {
            if files.isInstalled(pack) {
                states[pack.id] = .installed(files.installDirectory(pack))
            } else if FileManager.default.fileExists(atPath: files.stagingDirectory(pack).path) {
                states[pack.id] = .paused(completed: files.verifiedBytes(pack), total: pack.totalBytes)
            } else {
                states[pack.id] = .notInstalled(bytes: pack.totalBytes)
            }
        }
        downloader = ModelDownloader(
            configuration: configuration,
            target: { name in
                guard let (pack, file) = Self.resolve(name, in: packs) else { return nil }
                return .init(
                    url: pack.url(for: file),
                    destination: files.stagingDirectory(pack).appending(path: file.path))
            },
            events: { [weak self] event in
                // The main queue keeps events in order.
                DispatchQueue.main.async { MainActor.assumeIsolated { self?.handle(event) } }
            },
            finishedEvents: { [weak self] in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated { self?.sessionDidFinishEvents() }
                }
            })
        adoption = Task { [weak self] in await self?.adoptTasks() }
    }

    // MARK: Access

    public func pack(_ id: String) -> ModelPack? { packs.first { $0.id == id } }

    public func state(for id: String) -> ModelInstallState {
        states[id] ?? .failed(.unknownModel(id))
    }

    public func hasPartialDownload(_ id: String) -> Bool {
        guard let pack = pack(id) else { return false }
        return FileManager.default.fileExists(atPath: files.stagingDirectory(pack).path)
    }

    /// The folder of a completely installed current revision.
    public func directory(for id: String) -> URL? {
        if case .installed(let url) = states[id] { url } else { nil }
    }

    /// Where the engine may keep compiled models; removed together with the pack.
    public func cacheDirectory(for id: String) -> URL? {
        pack(id).map(files.cacheDirectory)
    }

    // MARK: Actions

    public func install(_ id: String) {
        guard let pack = pack(id) else { return }
        switch state(for: id) {
        case .downloading, .verifying, .installed: return
        case .notInstalled, .paused, .failed: break
        }
        do {
            try files.ensureSpace(for: pack)
        } catch {
            states[id] = .failed(error as? ModelStoreError ?? .network(error.localizedDescription))
            return
        }
        let generation = advance(id)
        cancelled.remove(id)
        deliveryContinues()
        meters[id] = DownloadSpeedMeter()
        states[id] = .downloading(completed: startCounting(pack), total: pack.totalBytes, bytesPerSecond: 0)
        Task {
            await adoption.value
            guard generations[id] == generation else { return }
            for file in files.missingFiles(pack) {
                let name = Self.name(file, of: pack)
                if downloader.isActive(name) { continue }
                let staged = files.stagingDirectory(pack).appending(path: file.path)
                let size = (try? FileManager.default.attributesOfItem(atPath: staged.path)[.size]) as? Int64
                // A file that arrived while the app was not running only needs its check.
                if size == file.size {
                    verify(file, of: pack)
                } else {
                    downloader.start(name)
                }
            }
            finishIfComplete(pack)
        }
    }

    /// Stops the download and keeps what has arrived.
    public func cancel(_ id: String) {
        guard let pack = pack(id) else { return }
        switch state(for: id) {
        case .downloading, .verifying: break
        case .notInstalled, .paused, .installed, .failed: return
        }
        _ = advance(id)
        cancelled.insert(id)
        downloader.cancel(packID: id, keepingResumeData: true)
        states[id] = .paused(completed: files.verifiedBytes(pack), total: pack.totalBytes)
    }

    /// Cancels any download and frees the installed model, partial files and compiled caches.
    public func remove(_ id: String) {
        guard let pack = pack(id) else { return }
        _ = advance(id)
        downloader.cancel(packID: id, keepingResumeData: false)
        do {
            try files.remove(pack)
            states[id] = .notInstalled(bytes: pack.totalBytes)
        } catch {
            states[id] = .failed(.network(error.localizedDescription))
        }
    }

    // MARK: Events

    private func adoptTasks() async {
        let names = await downloader.adopt()
        for pack in packs {
            guard names.contains(where: { $0.hasPrefix(pack.id + "/") }) else { continue }
            if generations[pack.id] == nil {
                if case .installed = state(for: pack.id) { continue }
                meters[pack.id] = DownloadSpeedMeter()
                states[pack.id] = .downloading(
                    completed: startCounting(pack), total: pack.totalBytes,
                    bytesPerSecond: 0)
            } else if case .downloading = state(for: pack.id) {
                continue
            } else {
                // Cancelled or removed before the system listed its tasks.
                downloader.cancel(packID: pack.id, keepingResumeData: false)
            }
        }
    }

    func handle(_ event: DownloadEvent) {
        deliveryContinues()
        guard !downloader.isDiscarded(event.identifier),
            let (pack, file) = Self.resolve(event.task, in: packs),
            !cancelled.contains(pack.id)
        else { return }
        // Events may have been queued before a removal or failure; a staged file is picked up later.
        switch state(for: pack.id) {
        case .installed, .failed, .notInstalled: return
        case .paused, .downloading, .verifying: break
        }
        switch event.kind {
        case .progress(let bytes):
            // Not live: cancelled meanwhile, or not yet adopted, which sets the state itself.
            guard downloader.isActive(event.task) else { return }
            count(bytes, of: file, in: pack)
            publishProgress(of: pack)
        case .finished:
            count(file.size, of: file, in: pack)
            verify(file, of: pack)
            if !downloader.hasTasks(packID: pack.id) {
                states[pack.id] = .verifying
            } else {
                publishProgress(of: pack)
            }
        case .failed(let error):
            fail(pack, error)
        case .interrupted:
            _ = advance(pack.id)
            downloader.cancel(packID: pack.id, keepingResumeData: true)
            states[pack.id] = .paused(completed: files.verifiedBytes(pack), total: pack.totalBytes)
        }
    }

    /// Reads the disk once, when a download starts or is picked up.
    private func startCounting(_ pack: ModelPack) -> Int64 {
        received[pack.id] = [:]
        receivedTotals[pack.id] = 0
        for file in pack.files where files.isVerified(file, of: pack) {
            count(file.size, of: file, in: pack)
        }
        return receivedTotals[pack.id] ?? 0
    }

    private func count(_ bytes: Int64, of file: ModelPack.File, in pack: ModelPack) {
        receivedTotals[pack.id, default: 0] += bytes - (received[pack.id]?[file.path] ?? 0)
        received[pack.id, default: [:]][file.path] = bytes
    }

    private func publishProgress(of pack: ModelPack) {
        let completed = min(pack.totalBytes, receivedTotals[pack.id] ?? 0)
        var meter = meters[pack.id] ?? DownloadSpeedMeter()
        let due = meter.record(totalBytes: completed)
        meters[pack.id] = meter
        if case .downloading = state(for: pack.id), !due { return }
        states[pack.id] = .downloading(
            completed: completed, total: pack.totalBytes,
            bytesPerSecond: meter.bytesPerSecond)
    }

    /// Hashes off the main actor.
    private func verify(_ file: ModelPack.File, of pack: ModelPack) {
        let name = Self.name(file, of: pack)
        guard verifying.insert(name).inserted else { return }
        let generation = generations[pack.id]
        let files = files
        Task {
            let result = await Task.detached { Result { try files.verify(file, of: pack) } }.value
            verifying.remove(name)
            defer { completeBackgroundEvents() }
            // Also after a resume: the new install counted before this check finished.
            if case .success = result { count(file.size, of: file, in: pack) }
            guard generations[pack.id] == generation else {
                resumeCheck(of: file, in: pack)
                return
            }
            switch result {
            case .success:
                finishIfComplete(pack)
            case .failure(let error):
                fail(pack, error as? ModelStoreError ?? .network(error.localizedDescription))
            }
        }
    }

    /// The download was cancelled or restarted while `file` was being hashed. An install that
    /// is running again skipped the file because of that check, so it is settled here.
    private func resumeCheck(of file: ModelPack.File, in pack: ModelPack) {
        switch state(for: pack.id) {
        case .downloading, .verifying: break
        case .paused, .failed, .installed, .notInstalled: return
        }
        if files.isVerified(file, of: pack) {
            finishIfComplete(pack)
        } else if FileManager.default.fileExists(
            atPath: files.stagingDirectory(pack).appending(path: file.path).path)
        {
            verify(file, of: pack)
        } else {
            downloader.start(Self.name(file, of: pack))
            publishProgress(of: pack)
        }
    }

    private func finishIfComplete(_ pack: ModelPack) {
        if case .installed = state(for: pack.id) { return }
        // Not complete while anything runs or is being checked, so the disk is not asked yet.
        guard !downloader.hasTasks(packID: pack.id),
            !verifying.contains(where: { $0.hasPrefix(pack.id + "/") })
        else { return }
        guard files.missingFiles(pack).isEmpty else {
            // Nothing left running, for example after a background launch delivered only some files.
            states[pack.id] = .paused(completed: files.verifiedBytes(pack), total: pack.totalBytes)
            return
        }
        states[pack.id] = .verifying
        do {
            try files.finalize(pack)
            states[pack.id] = .installed(files.installDirectory(pack))
        } catch {
            fail(pack, .network(error.localizedDescription))
        }
    }

    private func fail(_ pack: ModelPack, _ error: ModelStoreError) {
        _ = advance(pack.id)
        downloader.cancel(packID: pack.id, keepingResumeData: true)
        states[pack.id] = .failed(error)
    }

    /// A delivery ends after its events, so a "finished" seen before this activity is out of
    /// date. A handler already waiting is still owed for the delivery it came with.
    private func deliveryContinues() {
        if backgroundEventsCompletion == nil { sessionFinishedEvents = false }
    }

    func sessionDidFinishEvents() {
        sessionFinishedEvents = true
        completeBackgroundEvents()
    }

    private func completeBackgroundEvents() {
        // The system may suspend the app after this, so files are checked first.
        guard sessionFinishedEvents, verifying.isEmpty, let completion = backgroundEventsCompletion else { return }
        sessionFinishedEvents = false
        backgroundEventsCompletion = nil
        completion()
    }

    private func advance(_ id: String) -> Int {
        let next = (generations[id] ?? 0) + 1
        generations[id] = next
        return next
    }

    private nonisolated static func name(_ file: ModelPack.File, of pack: ModelPack) -> String {
        "\(pack.id)/\(pack.revision)/\(file.path)"
    }

    private nonisolated static func resolve(_ name: String, in packs: [ModelPack]) -> (ModelPack, ModelPack.File)? {
        let parts = name.split(separator: "/", maxSplits: 2).map(String.init)
        guard parts.count == 3,
            let pack = packs.first(where: { $0.id == parts[0] && $0.revision == parts[1] }),
            let file = pack.files.first(where: { $0.path == parts[2] })
        else { return nil }
        return (pack, file)
    }
}
