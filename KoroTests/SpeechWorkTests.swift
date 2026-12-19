import Foundation
import Testing

@testable import Koro

/// One speech job at a time, priorities and interruption, blocked jobs and space checks (docs/books-speech.md,
/// decisions 2 to 4, 16 and 17).
@MainActor
@Suite struct SpeechWorkTests {
    /// What the fake jobs did, in order.
    final class Log {
        var events: [String] = []
    }

    /// A job that runs until `release()`, and notices cancellation.
    final class Gate {
        private(set) var isOpen = false
        func release() { isOpen = true }
        func wait() async throws {
            while !isOpen {
                try Task.checkCancellation()
                try await Task.sleep(for: .milliseconds(5))
            }
        }
    }

    private func request(
        _ key: UUID, _ priority: SpeechWork.Priority, order: Int = 0, engine: SpeechEngineKind? = nil,
        space: (@Sendable () async throws -> Int64)? = nil
    ) -> SpeechWork.Request {
        SpeechWork.Request(
            key: key, kind: .generate, priority: priority, order: order, engine: engine, spaceNeeded: space)
    }

    private func request(
        _ priority: SpeechWork.Priority, order: Int = 0, engine: SpeechEngineKind? = nil,
        space: (@Sendable () async throws -> Int64)? = nil
    ) -> SpeechWork.Request {
        request(UUID(), priority, order: order, engine: engine, space: space)
    }

    private func work() -> SpeechWork {
        let work = SpeechWork()
        work.modelAvailable = { _ in true }
        work.availableSpace = { Int64.max }
        return work
    }

    private func job(_ name: String, _ log: Log, gate: Gate? = nil)
        -> @MainActor (
            @escaping @MainActor (WorkProgress) -> Void
        ) async throws -> String
    {
        { _ in
            log.events.append("start \(name)")
            do {
                try await gate?.wait()
            } catch {
                log.events.append("cancel \(name)")
                throw error
            }
            log.events.append("end \(name)")
            return name
        }
    }

    private func settle(_ condition: @MainActor () -> Bool) async {
        let deadline = ContinuousClock.now + .seconds(30)
        while !condition(), ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(5)) }
    }

    @Test func oneJobRunsAtATimeInArrivalOrder() async throws {
        let work = work()
        let log = Log()
        let first = Gate()
        let a = Task { try await work.run(request(.listen), operation: job("a", log, gate: first)) }
        await settle { log.events == ["start a"] }
        let b = Task { try await work.run(request(.listen), operation: job("b", log)) }
        let c = Task { try await work.run(request(.listen), operation: job("c", log)) }
        await settle { work.items.count == 3 }
        #expect(log.events == ["start a"])
        first.release()
        _ = try await (a.value, b.value, c.value)
        #expect(log.events == ["start a", "end a", "start b", "end b", "start c", "end c"])
        #expect(work.isIdle)
    }

    @Test func withinOnePriorityTheBookOrderGoesFirst() async throws {
        let work = work()
        let log = Log()
        let gate = Gate()
        let occupant = Task { try await work.run(request(.batch), operation: job("occupant", log, gate: gate)) }
        await settle { log.events == ["start occupant"] }
        let late = Task { try await work.run(request(.batch, order: 5), operation: job("chapter 5", log)) }
        let early = Task { try await work.run(request(.batch, order: 2), operation: job("chapter 2", log)) }
        await settle { work.items.count == 3 }
        gate.release()
        _ = try await (occupant.value, late.value, early.value)
        #expect(
            log.events.filter { $0.hasPrefix("start") } == ["start occupant", "start chapter 2", "start chapter 5"])
    }

    @Test func higherPriorityWaitingGoesBeforeLower() async throws {
        let work = work()
        let log = Log()
        let gate = Gate()
        let occupant = Task { try await work.run(request(.listen), operation: job("occupant", log, gate: gate)) }
        await settle { log.events == ["start occupant"] }
        let batch = Task { try await work.run(request(.batch), operation: job("batch", log)) }
        let ahead = Task { try await work.run(request(.ahead), operation: job("ahead", log)) }
        await settle { work.items.count == 3 }
        gate.release()
        _ = try await (occupant.value, batch.value, ahead.value)
        #expect(log.events.filter { $0.hasPrefix("start") } == ["start occupant", "start ahead", "start batch"])
    }

    @Test func listenInterruptsABatchJobWhichRunsAgainFromTheStart() async throws {
        let work = work()
        let log = Log()
        let batchGate = Gate()
        let batch = Task { try await work.run(request(.batch), operation: job("batch", log, gate: batchGate)) }
        await settle { log.events == ["start batch"] }
        let listen = Task { try await work.run(request(.listen), operation: job("listen", log)) }
        #expect(try await listen.value == "listen")
        await settle { log.events.filter { $0 == "start batch" }.count == 2 }
        batchGate.release()
        #expect(try await batch.value == "batch")
        #expect(
            log.events == [
                "start batch", "cancel batch", "start listen", "end listen", "start batch", "end batch",
            ])
    }

    @Test func listenInterruptsAnAheadJob() async throws {
        let work = work()
        let log = Log()
        let gate = Gate()
        let ahead = Task { try await work.run(request(.ahead), operation: job("ahead", log, gate: gate)) }
        await settle { log.events == ["start ahead"] }
        let listen = Task { try await work.run(request(.listen), operation: job("listen", log)) }
        _ = try await listen.value
        gate.release()
        _ = try await ahead.value
        #expect(log.events.first(where: { $0.hasPrefix("cancel") }) == "cancel ahead")
    }

    @Test func aheadDoesNotInterruptBatchAndListenDoesNotInterruptListen() async throws {
        let work = work()
        let log = Log()
        let gate = Gate()
        let batch = Task { try await work.run(request(.batch), operation: job("batch", log, gate: gate)) }
        await settle { log.events == ["start batch"] }
        let ahead = Task { try await work.run(request(.ahead), operation: job("ahead", log)) }
        await settle { work.items.count == 2 }
        try await Task.sleep(for: .milliseconds(50))
        #expect(log.events == ["start batch"])
        gate.release()
        _ = try await (batch.value, ahead.value)

        let log2 = Log()
        let gate2 = Gate()
        let first = Task { try await work.run(request(.listen), operation: job("first", log2, gate: gate2)) }
        await settle { log2.events == ["start first"] }
        let second = Task { try await work.run(request(.listen), operation: job("second", log2)) }
        await settle { work.items.count == 2 }
        try await Task.sleep(for: .milliseconds(50))
        #expect(log2.events == ["start first"])
        gate2.release()
        _ = try await (first.value, second.value)
        #expect(log2.events == ["start first", "end first", "start second", "end second"])
    }

    /// A chapter the user left drops below *listen*, so Play on another chapter interrupts it at once.
    @Test func aListenJobThatDropsInPriorityIsInterruptedByTheNextListen() async throws {
        let work = work()
        let log = Log()
        let gate = Gate()
        let left = UUID()
        let first = Task { try await work.run(request(left, .listen), operation: job("left", log, gate: gate)) }
        await settle { log.events == ["start left"] }
        work.setPriority(.batch, for: left)
        let next = Task { try await work.run(request(.listen), operation: job("next", log)) }
        _ = try await next.value
        gate.release()
        _ = try await first.value
        #expect(log.events.prefix(3) == ["start left", "cancel left", "start next"])
    }

    @Test func aWaitingJobRaisedToListenInterruptsABatchJob() async throws {
        let work = work()
        let log = Log()
        let gate = Gate()
        let waiting = UUID()
        let batch = Task { try await work.run(request(.batch), operation: job("batch", log, gate: gate)) }
        await settle { log.events == ["start batch"] }
        let raised = Task { try await work.run(request(waiting, .batch), operation: job("raised", log)) }
        await settle { work.items.count == 2 }
        work.setPriority(.listen, for: waiting)
        _ = try await raised.value
        gate.release()
        _ = try await batch.value
        #expect(log.events.prefix(3) == ["start batch", "cancel batch", "start raised"])
    }

    /// The listen request arrives after the batch job is granted its turn but before its work has started.
    @Test func anInterruptBeforeTheWorkHasStartedStillCancelsIt() async throws {
        let work = work()
        let log = Log()
        let gate = Gate()
        // The batch job is granted its turn, then waits for the space check (a real generation measures the disk
        // and the library there); the listen request arrives meanwhile, before the batch work exists.
        let slowCheck: @Sendable () async throws -> Int64 = {
            try await Task.sleep(for: .milliseconds(50))
            return 0
        }
        let batch = Task {
            try await work.run(request(.batch, space: slowCheck), operation: job("batch", log, gate: gate))
        }
        let listen = Task { try await work.run(request(.listen), operation: job("listen", log)) }
        // Without the cancel the batch job would hold the slot until the gate opens, and listen never starts.
        await settle { log.events.contains("start listen") }
        #expect(log.events.prefix(3) == ["start batch", "cancel batch", "start listen"])
        gate.release()
        #expect(try await listen.value == "listen")
        #expect(try await batch.value == "batch")
    }

    @Test func aBlockedJobIsSkippedAndRunsOnceItsModelIsInstalled() async throws {
        let work = work()
        var phononInstalled = false
        work.modelAvailable = { $0 == .kokoro || phononInstalled }
        let log = Log()
        let blockedKey = UUID()
        let blocked = Task {
            try await work.run(request(blockedKey, .listen, engine: .phonon), operation: job("phonon", log))
        }
        await settle { work.status(of: blockedKey) != nil }
        #expect(work.status(of: blockedKey) == .blocked("Phonon is not installed"))

        let other = Task { try await work.run(request(.batch, engine: .kokoro), operation: job("kokoro", log)) }
        #expect(try await other.value == "kokoro")
        #expect(log.events == ["start kokoro", "end kokoro"])
        #expect(work.status(of: blockedKey) == .blocked("Phonon is not installed"))

        phononInstalled = true
        work.modelsChanged()
        #expect(try await blocked.value == "phonon")
        #expect(work.isIdle)
    }

    @Test func notEnoughSpaceFailsTheJobAndTheQueueMovesOn() async throws {
        let work = work()
        work.availableSpace = { 1_000 }
        let log = Log()
        let big = Task {
            try await work.run(request(.listen, space: { 5_000 }), operation: job("big", log))
        }
        let small = Task { try await work.run(request(.batch, space: { 500 }), operation: job("small", log)) }
        await #expect(throws: SpeechWork.Failure.notEnoughSpace(needed: 5_000, available: 1_000)) {
            try await big.value
        }
        #expect(try await small.value == "small")
        #expect(log.events == ["start small", "end small"])
    }

    @Test func aFailedJobPassesItsErrorAndTheQueueMovesOn() async throws {
        struct Boom: Error, Equatable {}
        let work = work()
        let log = Log()
        let failing = Task { try await work.run(request(.listen)) { _ in throw Boom() } as String }
        let next = Task { try await work.run(request(.listen), operation: job("next", log)) }
        await #expect(throws: Boom.self) { try await failing.value }
        #expect(try await next.value == "next")
    }

    @Test func cancellingAWaitingAndARunningJobEndsThemWithCancellation() async throws {
        let work = work()
        let log = Log()
        let gate = Gate()
        let runningKey = UUID()
        let waitingKey = UUID()
        let running = Task {
            try await work.run(request(runningKey, .listen), operation: job("running", log, gate: gate))
        }
        await settle { log.events == ["start running"] }
        let waiting = Task { try await work.run(request(waitingKey, .listen), operation: job("waiting", log)) }
        await settle { work.item(for: waitingKey) != nil }
        work.cancel(waitingKey)
        await #expect(throws: CancellationError.self) { try await waiting.value }
        work.cancel(runningKey)
        await #expect(throws: CancellationError.self) { try await running.value }
        #expect(log.events == ["start running", "cancel running"])
        #expect(work.isIdle)
    }

    /// Retry or Generate right after a cancel: the cancelled work is still unwinding.
    /// Cancelled after its turn was granted, while the space is checked: its work must never start.
    @Test func aCancelDuringTheSpaceCheckStopsTheWorkBeforeItStarts() async throws {
        let work = work()
        let log = Log()
        let key = UUID()
        let slowCheck: @Sendable () async throws -> Int64 = {
            try await Task.sleep(for: .milliseconds(50))
            return 0
        }
        let task = Task {
            try await work.run(request(key, .listen, space: slowCheck), operation: job("work", log))
        }
        await settle { work.status(of: key) == .running }
        work.cancel(key)
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(log.events.isEmpty)
        #expect(work.isIdle)
    }

    @Test func aChapterCancelledWhileRunningCanBeQueuedAgainAtOnce() async throws {
        let work = work()
        let log = Log()
        let gate = Gate()
        let key = UUID()
        let first = Task { try await work.run(request(key, .listen), operation: job("first", log, gate: gate)) }
        await settle { log.events == ["start first"] }
        work.cancel(key)
        let second = Task { try await work.run(request(key, .listen), operation: job("second", log)) }
        #expect(try await second.value == "second")
        await #expect(throws: CancellationError.self) { try await first.value }
        #expect(work.isIdle)
    }

    @Test func cancellingTheCallerLeavesTheQueue() async throws {
        let work = work()
        let log = Log()
        let gate = Gate()
        let running = Task { try await work.run(request(.listen), operation: job("running", log, gate: gate)) }
        await settle { log.events == ["start running"] }
        let waiting = Task { try await work.run(request(.listen), operation: job("waiting", log)) }
        await settle { work.items.count == 2 }
        waiting.cancel()
        await #expect(throws: CancellationError.self) { try await waiting.value }
        running.cancel()
        await #expect(throws: CancellationError.self) { try await running.value }
        #expect(work.isIdle)
        #expect(!log.events.contains("start waiting"))
    }

    @Test func oneRequestPerKey() async throws {
        let work = work()
        let gate = Gate()
        let key = UUID()
        let first = Task { try await work.run(request(key, .batch), operation: job("a", Log(), gate: gate)) }
        await settle { work.item(for: key) != nil }
        await #expect(throws: SpeechWork.Failure.alreadyQueued) {
            try await work.run(request(key, .listen), operation: job("b", Log()))
        }
        gate.release()
        _ = try await first.value
    }

    @Test func progressIsShownWhileRunning() async throws {
        let work = work()
        let gate = Gate()
        let key = UUID()
        let task = Task {
            try await work.run(request(key, .listen)) { report in
                report(WorkProgress(fraction: 0.95, stage: "Encoding audio", remaining: nil))
                try await gate.wait()
                return 1
            }
        }
        await settle { work.progress(of: key) != nil }
        #expect(work.progress(of: key)?.fraction == 0.95)
        #expect(work.status(of: key) == .running)
        gate.release()
        _ = try await task.value
        #expect(work.progress(of: key) == nil)
    }

    // MARK: Space

    @Test func generationSpaceCountsTheSamplesTheEncodedFileAndTheMargin() {
        let hour = SpeechSpace.generation(duration: 3600)
        #expect(hour == Int64((350_000_000.0 + 29_000_000.0) * 1.5))
        #expect(SpeechSpace.generation(duration: 1800) == hour / 2)
    }

    @Test func durationIsEstimatedFromTheCharactersPerSecondAndTheSpeed() {
        #expect(SpeechSpace.estimatedDuration(characters: 1500, speed: 1, charactersPerSecond: 15) == 100)
        #expect(SpeechSpace.estimatedDuration(characters: 1500, speed: 2, charactersPerSecond: 15) == 50)
    }

    @Test func charactersPerSecondIsTheMedianOfGeneratedChapters() {
        // A 64 kbit/s file of 800 000 bytes is 100 seconds.
        let samples: [(characters: Int, fileSize: Int64, speed: Double)] = [
            (1500, 800_000, 1), (3000, 800_000, 1), (3000, 800_000, 2), (0, 800_000, 1), (900, 0, 1),
        ]
        // 15, 30 and 15 characters per second at speed 1; chapters without text or size are ignored.
        #expect(SpeechSpace.charactersPerSecond(samples: samples) == 15)
        #expect(SpeechSpace.charactersPerSecond(samples: []) == SpeechSpace.defaultCharactersPerSecond)
    }

    @Test func alignmentAndCopySpaceCountTheFileAndTheMargin() {
        #expect(SpeechSpace.copy(fileSize: 100) == 150)
        #expect(SpeechSpace.alignment(duration: 0, fileSize: 1000) == 1500)
        #expect(SpeechSpace.alignment(duration: 3600, fileSize: 0) == Int64(150_000_000.0 * 1.5))
    }
}
