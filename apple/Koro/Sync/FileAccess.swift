import Foundation
import KoroBindings
import Synchronization

/// Files that another process can be loading or writing, such as iCloud Drive. Everything here blocks its thread.
nonisolated enum FileAccess {
    /// Gives `work` a file the user picked, once it is whole: one that is in iCloud alone is loaded first. That can take long. It ends when
    /// `isCancelled` is set, and after `longest` seconds, for a small file that nobody can cancel.
    static func reading<T>(_ file: URL, isCancelled: Flag? = nil, longest: TimeInterval = .infinity, _ work: (URL) throws -> T) throws -> T {
        let scoped = file.startAccessingSecurityScopedResource()
        defer { if scoped { file.stopAccessingSecurityScopedResource() } }
        let end = Date.now.addingTimeInterval(longest)
        do {
            return try coordinate(.reading(file), endsWhen: { isCancelled?.isSet == true || Date.now > end }, work)
        } catch CocoaError.userCancelled where isCancelled?.isSet != true {
            throw LibraryError.Failed(reason: String(localized: "the file did not arrive in time"))
        }
    }

    /// Seconds to wait for a text or an image.
    static let short: TimeInterval = 60

    enum Access {
        case reading(URL, NSFileCoordinator.ReadingOptions = [])
        case writing(URL, NSFileCoordinator.WritingOptions)
    }

    /// Runs `work` with the access. Waiting for it ends with `CocoaError.userCancelled` once `endsWhen` says so, which is
    /// asked a few times a second. Work that has begun is not interrupted.
    static func coordinate<T>(
        _ access: Access, endsWhen: @escaping @Sendable () -> Bool, _ work: (URL) throws -> T
    ) throws -> T {
        let coordinator = Coordinator()
        let timer = DispatchSource.makeTimerSource(queue: .global(qos: .userInitiated))
        timer.schedule(deadline: .now() + 0.2, repeating: 0.2)
        timer.setEventHandler { if endsWhen() { coordinator.value.cancel() } }
        timer.activate()
        defer { timer.cancel() }
        var (refused, result) = (NSError?.none, Result<T, any Error>?.none)
        func run(_ there: URL) {
            timer.cancel()
            result = Result { try work(there) }
        }
        switch access {
        case .reading(let file, let options):
            coordinator.value.coordinate(readingItemAt: file, options: options, error: &refused, byAccessor: run)
        case .writing(let file, let options):
            coordinator.value.coordinate(writingItemAt: file, options: options, error: &refused, byAccessor: run)
        }
        guard let result else { throw refused ?? CocoaError(.fileReadUnknown) }
        return try result.get()
    }

    /// `cancel` may be called from any thread.
    private final class Coordinator: @unchecked Sendable {
        let value = NSFileCoordinator()
    }
}
