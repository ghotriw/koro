import Foundation
import Observation

/// The long-running work that writes into the library: speech generation, alignment, book creation and EPUB
/// import. Each runs as a task started through `run`, so erasing the library can cancel all of it and wait until
/// it has stopped, before any file or the store is removed.
///
/// Nothing in it is observed: `Observable` is for the environment, from which the screens take it.
@MainActor
public final class LibraryActivity: Observable {
    private var tasks: [UUID: Task<Void, Never>] = [:]

    public init() {}

    public var isIdle: Bool { tasks.isEmpty }

    /// Starts `work` on the main actor and tracks it until it finishes.
    @discardableResult
    public func run(_ work: @escaping @MainActor () async -> Void) -> Task<Void, Never> {
        let id = UUID()
        let task = Task { @MainActor [weak self] in
            await work()
            self?.tasks[id] = nil
        }
        tasks[id] = task
        return task
    }

    /// Cancels everything that runs and returns once all of it has finished. Work that ignores cancellation is
    /// waited for, so nothing writes into the library afterwards.
    public func cancelAllAndWait() async {
        while !tasks.isEmpty {
            let running = Array(tasks.values)
            running.forEach { $0.cancel() }
            for task in running { await task.value }  // each removes itself when it ends
        }
    }
}
