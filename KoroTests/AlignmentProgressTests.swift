import SpeechAlignmentCore
import SpeechAlignmentRuntime
import Testing

@testable import Koro
@testable import KoroLibrary

@MainActor
@Test func alignmentReportsStagePercentSeparatelyFromOverallProgress() {
    let service = AlignmentBookCreationService()
    var latest: WorkProgress?
    service.onProgress = { latest = $0 }
    service.updateProgress(for: .preparingAudio)
    #expect(latest?.remaining == nil)
    service.updateProgress(for: .convertingAudio(fraction: 0.02))
    #expect(latest?.remaining == nil)
    service.updateProgress(for: .convertingAudio(fraction: 0.5))
    #expect(latest?.fraction == service.progress)
    #expect(latest?.stagePercent == 50)
    #expect(latest?.remaining == nil)
    #expect(abs(service.progress - 0.105) < 0.0001)
    service.updateProgress(for: .convertingAudio(fraction: 0.4))
    #expect(abs(service.progress - 0.105) < 0.0001)
    service.updateProgress(for: .synthesizing)
    service.updateProgress(for: .convertingAudio(fraction: 1))
    #expect(latest?.remaining == nil)
    #expect(latest?.fraction == 0.18)
    #expect(latest?.stagePercent == nil)
    service.updateProgress(for: .alignment(.coarsePass))
    service.updateProgress(for: .alignment(.forward(row: 500, total: 2000)))
    #expect(latest?.stagePercent == 25)
    service.updateProgress(for: .alignment(.finePass))
    #expect(latest?.stagePercent == nil)
    service.updateProgress(for: .alignment(.forward(row: 500, total: 1000)))
    #expect(latest?.stagePercent == 50)
}
