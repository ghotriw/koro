import Foundation
import Testing

@testable import ForcedAlignment

/// Ignores its cancellation, as a system call may.
private func busy(seconds: Double) async {
    await withCheckedContinuation { continuation in
        DispatchQueue.global().asyncAfter(deadline: .now() + seconds) { continuation.resume() }
    }
}

@Test func workThatStandsStillIsGivenUp() async {
    let began = ContinuousClock.now
    await #expect(throws: StoodStill.self) {
        try await waitWhileMoving(patience: 4, second: .milliseconds(50)) { moved in
            moved()
            await busy(seconds: 5)
        }
    }
    #expect(ContinuousClock.now - began < .seconds(4))
}

@Test func slowWorkThatMovesIsWaitedFor() async throws {
    let result = try await waitWhileMoving(patience: 8, second: .milliseconds(100)) { moved in
        for _ in 1...15 {
            try await Task.sleep(for: .milliseconds(100))
            moved()
        }
        return 7
    }
    #expect(result == 7)
}

@Test func cancellingDoesNotWaitForTheWork() async {
    let began = ContinuousClock.now
    let task = Task { try await waitWhileMoving(patience: 60) { _ in await busy(seconds: 5) } }
    task.cancel()
    await #expect(throws: CancellationError.self) { try await task.value }
    #expect(ContinuousClock.now - began < .seconds(4))
}

@Test func onlyAFurtherShareOrTheNextPhaseIsProgress() {
    let furthest = FurthestProgress()
    let reports: [RecognitionProgress] = [
        .downloadingModel(0), .downloadingModel(0), .downloadingModel(0.5), .downloadingModel(0.4), .listening(0),
        .listening(0), .listening(0.2), .downloadingModel(0.9), .listening(0.1), .listening(0.3),
    ]
    #expect(
        reports.map(furthest.advances) == [true, false, true, false, true, false, true, false, false, true])
}

@Test func aFractionThatIsNoFractionDoesNotReachTheCaller() {
    #expect(RecognitionProgress.listening(.nan).valid == nil)
    #expect(RecognitionProgress.listening(.infinity).valid == .listening(1))
    #expect(RecognitionProgress.downloadingModel(-3).valid == .downloadingModel(0))
    #expect(RecognitionProgress.listening(0.4).valid == .listening(0.4))
}
