import KoroBindings
import SwiftUI

#if os(iOS)
    import UIKit
#endif

/// The audio that is being made, for the screens. The core decides which is next; this gives it a thread, and calls it whenever there can be something to do.
@Observable
final class WorkModel {
    struct Progress: Equatable {
        var entry: String
        var percent: Int
    }

    /// Grows with every change of a job, and a screen asks again.
    private(set) var revision = 0
    /// What is being made at this moment.
    private(set) var progress: Progress?

    /// Told what went wrong with the library. A job that fails says so itself.
    @ObservationIgnored var failed: (String) -> Void = { _ in }
    nonisolated private let core: any KoroWorkProtocol
    @ObservationIgnored private let folder: URL
    @ObservationIgnored private let awake: any Awake
    @ObservationIgnored private let queue = DispatchQueue(label: "ghotriw.Koro.work", qos: .userInitiated)
    @ObservationIgnored private var isWorking = false
    /// Something came since the last call began.
    @ObservationIgnored private var isDue = false
    /// The model takes much memory, and goes a while after the last call.
    @ObservationIgnored private let idle: Duration
    @ObservationIgnored private var unloading: Task<Void, Never>?

    init(_ core: any KoroWorkProtocol, folder: URL, awake: any Awake = SystemAwake(), idle: Duration = .seconds(60)) {
        (self.core, self.folder, self.awake, self.idle) = (core, folder, awake, idle)
    }

    /// A job, or the models that speak: a screen shows both, and there can be something to do.
    func changed() {
        revision += 1
        wake()
    }

    /// There can be something to do: a job, a model, or nobody listens any more.
    func wake() {
        isDue = true
        guard !isWorking else { return }
        isWorking = true
        unloading?.cancel()
        Task {
            while isDue {
                isDue = false
                await work()
            }
            isWorking = false
            unloading = Task { [core, idle] in
                guard (try? await Task.sleep(for: idle)) != nil else { return }
                _ = await blocking { core.unloadModel() }
            }
        }
    }

    private func work() async {
        let tools = SystemTools(folder: folder) { [weak self] entry, percent in
            DispatchQueue.main.async { self?.show(entry, percent) }
        }
        do {
            while try await blocking(on: queue, { [core] in try core.work(tools: tools) }) {}
        } catch {
            failed(error.text)
        }
        progress = nil
        awake.letGo()
    }

    private func show(_ entry: String, _ percent: UInt8) {
        // One that comes after its call is of no interest.
        guard isWorking else { return }
        progress = Progress(entry: entry, percent: Int(percent))
        awake.hold()
    }

    /// iOS lets nobody work in the background. What runs stops soon, and goes on later.
    func pause(_ isPaused: Bool) {
        core.setPaused(isPaused: isPaused)
        if !isPaused { wake() }
    }

    /// As `LibraryModel.ask`. Changes go through `LibraryModel.changeJobs`.
    func ask<T: Sendable>(_ work: @escaping @Sendable (any KoroWorkProtocol) throws -> T) async throws -> T {
        let found = try await blocking { [core] in try work(core) }
        try Task.checkCancellation()
        return found
    }

    /// Blocks: for the queue of the changes.
    nonisolated func now(_ work: @Sendable (any KoroWorkProtocol) throws -> Void) throws { try work(core) }
}

/// Keeps the device from falling asleep while it works.
protocol Awake: AnyObject {
    /// Until it is let go. Asked again it stays held.
    func hold()
    func letGo()
}

final class SystemAwake: Awake {
    #if os(macOS)
        private var activity: (any NSObjectProtocol)?
    #endif

    func hold() {
        #if os(macOS)
            guard activity == nil else { return }
            activity = ProcessInfo.processInfo.beginActivity(
                options: [.userInitiated, .idleSystemSleepDisabled], reason: "Making audio")
        #else
            UIApplication.shared.isIdleTimerDisabled = true
        #endif
    }

    func letGo() {
        #if os(macOS)
            activity.map(ProcessInfo.processInfo.endActivity)
            activity = nil
        #else
            UIApplication.shared.isIdleTimerDisabled = false
        #endif
    }
}
