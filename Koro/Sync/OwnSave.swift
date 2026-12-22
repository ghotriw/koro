import Foundation
import Synchronization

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
