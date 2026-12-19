import SpeechAlignmentRuntime
import Testing

@testable import Koro

@MainActor
@Test func conversionReportsStagePercentAndTimeAlongsideOverallProgress() {
    let service = AlignmentBookCreationService()
    var latest: WorkProgress?
    service.onProgress = { latest = $0 }
    service.updateProgress(for: .preparingAudio)
    #expect(latest?.conversionPercent == nil)
    service.updateProgress(for: .convertingAudio(fraction: 0.02, elapsed: 2))
    #expect(latest?.remaining == nil)
    service.updateProgress(for: .convertingAudio(fraction: 0.5, elapsed: 8))
    #expect(latest?.conversionPercent == 50)
    #expect(latest?.remaining == 8)
    #expect(abs(service.progress - 0.105) < 0.0001)
    service.updateProgress(for: .convertingAudio(fraction: 0.4, elapsed: 7))
    #expect(latest?.conversionPercent == 50)
    service.updateProgress(for: .synthesizing)
    service.updateProgress(for: .convertingAudio(fraction: 1, elapsed: 16))
    #expect(latest?.conversionPercent == nil)
    #expect(latest?.remaining == nil)
    #expect(latest?.fraction == 0.18)
}
