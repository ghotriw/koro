import Foundation
import KoroModels
import Observation
import SwiftData

/// How far a speech job has got. Generation counts synthesis for 90 % and the M4A encoding for the last 10 %.
nonisolated struct WorkProgress: Equatable, Sendable {
    var fraction: Double
    var stage: String
    var remaining: TimeInterval?
    var conversionPercent: Int?
}

/// In increasing urgency: *batch* (the audio screen), *ahead* (generating ahead of the listener) and *listen*
/// (the chapter the user waits for, or an ordinary entry's own command).
nonisolated enum SpeechPriority: Int, Comparable, Codable, Sendable {
    case batch, ahead, listen

    static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }
}

/// The only way to run a generation or an alignment: one at a time in the whole app, for book chapters and for
/// ordinary entries (docs/books-speech.md, decisions 2 to 4, 16 and 17).
///
/// A request waits for its turn, runs, and is either finished, failed or cancelled. Requests are ordered by
/// priority, then by `order` (a book's chapter order), then by arrival. A *listen* request interrupts a running one of
/// lower priority: the running work is cancelled and starts over later with its current priority, which
/// `run` does itself, so a caller sees only the final result. Other requests wait their turn: equal priority, or
/// *ahead* over *batch*, never interrupts. A request whose engine's model is not installed is blocked: it is skipped, and runs once the model is.
@MainActor @Observable
final class SpeechWork {
    static let shared = SpeechWork()

    /// In increasing urgency: *batch* (the audio screen), *ahead* (generating ahead of the listener) and *listen*
    /// (the chapter the user waits for, or an ordinary entry's own command).
    typealias Priority = SpeechPriority

    enum Kind: Sendable { case generate, align }

    struct Request: Sendable {
        /// The chapter or entry the work is for, or a new id when there is no entry yet. One request per key.
        var key: UUID
        var kind: Kind
        var priority: Priority
        /// Within one priority, the lower goes first: a book's chapter order.
        var order: Int = 0
        /// The engine whose model the work needs; nil when it needs none.
        var engine: SpeechEngineKind?
        /// The free space the work needs, in bytes, asked just before it starts.
        var spaceNeeded: (@Sendable () async throws -> Int64)?
    }

    enum Status: Equatable, Sendable {
        case waiting
        case running
        /// Cannot start yet: the reason, such as "Phonon is not installed".
        case blocked(String)
    }

    struct Item: Identifiable, Sendable {
        let id = UUID()
        var request: Request
        fileprivate(set) var sequence: Int
        fileprivate(set) var status: Status = .waiting
        fileprivate(set) var progress: WorkProgress?
    }

    enum Failure: LocalizedError, Equatable {
        case alreadyQueued
        case notEnoughSpace(needed: Int64, available: Int64)

        var errorDescription: String? {
            switch self {
            case .alreadyQueued: "Speech is already being made for this item."
            case .notEnoughSpace(let needed, let available):
                "Not enough free space: \(Self.size(needed)) needed, \(Self.size(available)) available."
            }
        }

        private static func size(_ bytes: Int64) -> String {
            ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
        }
    }

    /// Told when a request's status changes: waiting, running or blocked. Not told when it ends.
    @ObservationIgnored var onStatusChange: ((UUID, Status) -> Void)?

    /// The requests waiting, blocked or running, in no particular order.
    private(set) var items: [Item] = []

    /// Whether the model of an engine is installed. Replaced in tests.
    @ObservationIgnored var modelAvailable: (SpeechEngineKind) -> Bool = { kind in
        ModelStore.shared.modelDirectory(kind.rawValue) != nil
    }

    /// Free bytes for important data on the volume that holds the audio. Replaced in tests.
    @ObservationIgnored var availableSpace: () -> Int64 = {
        let url = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let values = try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        return values?.volumeAvailableCapacityForImportantUsage ?? Int64.max
    }

    /// What a request holds while it runs or waits. Not observed.
    private final class Hold {
        var turn: CheckedContinuation<Void, Error>?
        var task: Task<Void, Never>?
        var interrupted = false
        var cancelled = false
    }

    @ObservationIgnored private var holds: [UUID: Hold] = [:]
    @ObservationIgnored private var runningID: UUID?
    @ObservationIgnored private var sequence = 0
    @ObservationIgnored private var watchingModels = false

    init() {}

    // MARK: Reading

    func item(for key: UUID) -> Item? { items.first { $0.request.key == key } }

    func status(of key: UUID) -> Status? { item(for: key)?.status }

    func progress(of key: UUID) -> WorkProgress? { item(for: key)?.progress }

    var isIdle: Bool { items.isEmpty }

    /// Whether `key` has a request that is not running yet.
    func isWaiting(_ key: UUID) -> Bool {
        switch status(of: key) {
        case .waiting?, .blocked?: true
        case .running?, nil: false
        }
    }

    // MARK: Running

    /// Waits for the turn, runs `operation` and returns its result. `operation` may run again from the start when
    /// a more urgent request interrupts it, so it must keep no state between runs. It reports progress through the
    /// closure it is given. Cancelling the calling task, or `cancel(_:)`, ends the request with
    /// `CancellationError`. A failure of `operation`, or too little space, ends it with that error and the queue
    /// moves on.
    func run<T: Sendable>(
        _ request: Request,
        operation: @escaping @MainActor (_ report: @escaping @MainActor (WorkProgress) -> Void) async throws -> T
    ) async throws -> T {
        guard item(for: request.key) == nil else { throw Failure.alreadyQueued }
        sequence += 1
        let item = Item(request: request, sequence: sequence)
        let id = item.id
        items.append(item)
        holds[id] = Hold()
        defer {
            items.removeAll { $0.id == id }
            holds[id] = nil
            schedule()
        }

        while true {
            try await waitForTurn(id)
            do {
                if let needed = request.spaceNeeded {
                    let required = try await needed()
                    let available = availableSpace()
                    guard available >= required else {
                        throw Failure.notEnoughSpace(needed: required, available: available)
                    }
                }
            } catch {
                release(id)
                throw error
            }
            let hold = holds[id]
            // Cancelled while the space was checked: there is no task to cancel yet, so none is made.
            if hold?.cancelled == true || Task.isCancelled {
                release(id)
                throw CancellationError()
            }
            let task = Task { @MainActor [self] in
                // The result goes through a box: `Task` of a throwing body would need `T` in its signature.
                do {
                    let value = try await operation { [self] progress in
                        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
                        items[index].progress = progress
                    }
                    outcomes[id] = .success(value)
                } catch {
                    outcomes[id] = .failure(error)
                }
            }
            hold?.task = task
            // An interrupt that came between the grant and this task's start had nothing to cancel.
            if hold?.interrupted == true { task.cancel() }
            await withTaskCancellationHandler {
                await task.value
            } onCancel: {
                task.cancel()
            }
            let outcome = outcomes.removeValue(forKey: id)
            let wasInterrupted = hold?.interrupted == true && hold?.cancelled != true && !Task.isCancelled
            release(id)
            switch outcome {
            case .success(let value as T)?:
                return value
            case .failure(let error)?:
                if wasInterrupted {
                    requeue(id)
                    continue
                }
                throw hold?.cancelled == true ? CancellationError() : error
            default:
                if wasInterrupted {
                    requeue(id)
                    continue
                }
                throw CancellationError()
            }
        }
    }

    @ObservationIgnored private var outcomes: [UUID: Result<any Sendable, Error>] = [:]

    /// Ends the request of `key`, waiting or running. Its `run` throws `CancellationError`.
    func cancel(_ key: UUID) {
        guard let item = item(for: key), let hold = holds[item.id] else { return }
        hold.cancelled = true
        // The request is over for everyone who looks it up by `key`, while its work unwinds: a Retry or Generate
        // right after the cancel starts a new request instead of colliding with this one.
        if let index = items.firstIndex(where: { $0.id == item.id }) { items[index].request.key = UUID() }
        if let turn = hold.turn {
            hold.turn = nil
            turn.resume(throwing: CancellationError())
        }
        hold.task?.cancel()
    }

    /// Changes the priority of the request of `key`: a chapter the user now waits for, or one they left.
    func setPriority(_ priority: Priority, for key: UUID) {
        guard let index = items.firstIndex(where: { $0.request.key == key }),
            items[index].request.priority != priority
        else { return }
        items[index].request.priority = priority
        schedule()
    }

    /// Looks again at blocked requests, after a model was installed or removed.
    func modelsChanged() { schedule() }

    // MARK: Scheduling

    private func waitForTurn(_ id: UUID) async throws {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                guard !Task.isCancelled, let hold = holds[id], !hold.cancelled else {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                hold.turn = continuation
                schedule()
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                guard let self, let hold = self.holds[id], let turn = hold.turn else { return }
                hold.turn = nil
                turn.resume(throwing: CancellationError())
            }
        }
    }

    private func setStatus(_ status: Status, at index: Int) {
        items[index].status = status
        onStatusChange?(items[index].request.key, status)
    }

    /// The running request has ended; its slot is free.
    private func release(_ id: UUID) {
        if runningID == id { runningID = nil }
        schedule()
    }

    /// An interrupted request waits again with its current priority.
    private func requeue(_ id: UUID) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        setStatus(.waiting, at: index)
        items[index].progress = nil
        holds[id]?.interrupted = false
        holds[id]?.task = nil
    }

    private func schedule() {
        updateBlocked()
        let candidates = items.filter { $0.status == .waiting && holds[$0.id]?.turn != nil }
        guard
            let next = candidates.min(by: { lhs, rhs in
                (-lhs.request.priority.rawValue, lhs.request.order, lhs.sequence)
                    < (-rhs.request.priority.rawValue, rhs.request.order, rhs.sequence)
            })
        else { return }

        if let runningID {
            // Only a *listen* request interrupts, a running job of lower priority, and once.
            guard let running = items.first(where: { $0.id == runningID }),
                next.request.priority == .listen, running.request.priority < .listen, let hold = holds[runningID],
                !hold.interrupted
            else { return }
            hold.interrupted = true
            hold.task?.cancel()
            return
        }
        guard let index = items.firstIndex(where: { $0.id == next.id }), let turn = holds[next.id]?.turn else {
            return
        }
        setStatus(.running, at: index)
        runningID = next.id
        holds[next.id]?.turn = nil
        turn.resume()
    }

    /// Marks requests whose model is missing as blocked, and unblocks those whose model arrived.
    private func updateBlocked() {
        for index in items.indices where items[index].status != .running {
            let reason = items[index].request.engine.flatMap { kind in
                modelAvailable(kind) ? nil : "\(kind.title) is not installed"
            }
            let status: Status = reason.map { .blocked($0) } ?? .waiting
            if items[index].status != status { setStatus(status, at: index) }
        }
        watchModelsIfBlocked()
    }

    /// While something is blocked, look again when a model's state changes.
    private func watchModelsIfBlocked() {
        guard !watchingModels, items.contains(where: { if case .blocked = $0.status { true } else { false } })
        else { return }
        watchingModels = true
        withObservationTracking {
            for kind in SpeechEngineKind.allCases { _ = modelAvailable(kind) }
        } onChange: { [weak self] in
            Task { @MainActor in
                self?.watchingModels = false
                self?.schedule()
            }
        }
    }
}

// MARK: - Space

/// What a job needs from the disk, estimated before it starts (decision 17).
nonisolated enum SpeechSpace {
    /// Rendered 24 kHz mono float samples, kept until the encoder has read them.
    static let pcmBytesPerHour: Double = 350_000_000
    /// The M4A the encoder writes, at 64 kbit/s.
    static let m4aBytesPerHour: Double = 29_000_000
    /// What the estimates may be off by.
    static let margin = 1.5
    /// Speech at speed 1, in characters per second, until chapters measured on this device say otherwise.
    static let defaultCharactersPerSecond = 15.0

    /// Space for generating audio of `duration` seconds, with the margin.
    static func generation(duration: TimeInterval) -> Int64 {
        Int64((duration / 3600 * (pcmBytesPerHour + m4aBytesPerHour) * margin).rounded(.up))
    }

    /// The duration of speech for `characters` at `speed`.
    static func estimatedDuration(characters: Int, speed: Double, charactersPerSecond: Double) -> TimeInterval {
        Double(characters) / (max(charactersPerSecond, 1) * max(speed, 0.1))
    }

    /// Alignment holds the user's file, the audio it writes (at most 96 kbit/s) and a reference voice. These
    /// bytes per hour are an estimate to be checked on a device, not a measurement.
    static let alignmentBytesPerHour: Double = 150_000_000

    /// Space for aligning a file of `duration` seconds and `fileSize` bytes, with the margin.
    static func alignment(duration: TimeInterval, fileSize: Int64) -> Int64 {
        Int64(((duration / 3600 * alignmentBytesPerHour + Double(fileSize)) * margin).rounded(.up))
    }

    /// Space for copying a chosen file: its size plus the margin.
    static func copy(fileSize: Int64) -> Int64 { Int64((Double(fileSize) * margin).rounded(.up)) }

    /// Characters per second at speed 1, as the median of chapters generated here. The duration of a chapter
    /// is read from its file's size: the encoder writes 64 kbit/s.
    static func charactersPerSecond(
        samples: [(characters: Int, fileSize: Int64, speed: Double)]
    ) -> Double {
        let measured = samples.compactMap { sample -> Double? in
            let seconds = Double(sample.fileSize) * 8 / 64_000
            guard sample.characters > 0, seconds > 0, sample.speed > 0 else { return nil }
            return Double(sample.characters) / (seconds * sample.speed)
        }.sorted()
        guard !measured.isEmpty else { return defaultCharactersPerSecond }
        return measured[measured.count / 2]
    }

    /// The measurement from the generated chapters in `context`; the default without any.
    @MainActor
    static func charactersPerSecond(in context: ModelContext?) -> Double {
        guard let context else { return defaultCharactersPerSecond }
        var descriptor = FetchDescriptor<Entry>(
            predicate: #Predicate { $0.audioOriginData != nil && $0.fileSize != nil && $0.renderedTextLength != nil })
        descriptor.fetchLimit = 60
        let entries = (try? context.fetch(descriptor)) ?? []
        return charactersPerSecond(
            samples: entries.compactMap { entry in
                guard let generated = entry.audioOrigin?.generated, let length = entry.renderedTextLength,
                    let size = entry.fileSize
                else { return nil }
                return (length, size, generated.speed)
            })
    }
}
