import Foundation

struct StoodStill: Error {}

private enum Event<Value: Sendable>: Sendable {
    case moved
    case finished(Result<Value, any Error>)
    case tick
}

/// Waits for `work` only while it reports anything, and never for work that ignores its cancellation. `patience` counts
/// seconds this process runs, not those iOS keeps it suspended.
func waitWhileMoving<Value: Sendable>(
    patience: Int, second: Duration = .seconds(1),
    work: @escaping @Sendable (_ moved: @escaping @Sendable () -> Void) async throws -> Value
) async throws -> Value {
    let (events, continuation) = AsyncStream.makeStream(of: Event<Value>.self)
    let worker = Task {
        do {
            continuation.yield(.finished(.success(try await work { continuation.yield(.moved) })))
        } catch {
            continuation.yield(.finished(.failure(error)))
        }
    }
    let clock = Task {
        while !Task.isCancelled {
            try await Task.sleep(for: second)
            continuation.yield(.tick)
        }
    }
    defer {
        clock.cancel()
        worker.cancel()
        continuation.finish()
    }
    var still = 0
    for await event in events {
        switch event {
        case .moved: still = 0
        case .finished(let result):
            try Task.checkCancellation()
            return try result.get()
        case .tick:
            still += 1
            if still >= patience { throw StoodStill() }
        }
    }
    // The stream has no end of its own: this task was cancelled.
    throw CancellationError()
}
