import ForcedAlignment
import KoroAlignment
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
    service.updateProgress(for: .alignment(.synthesizingReference))
    service.updateProgress(for: .convertingAudio(fraction: 1))
    #expect(latest?.remaining == nil)
    #expect(latest?.fraction == 0.18)
    #expect(latest?.stagePercent == nil)
    service.updateProgress(for: .alignment(.recognizing(.downloadingModel(0.3))))
    #expect(latest?.stage == "Downloading speech model" && latest?.stagePercent == 30)
    service.updateProgress(for: .alignment(.recognizing(.listening(0.75))))
    #expect(latest?.stage == "Recognizing speech" && latest?.stagePercent == 75)
    #expect(abs(service.progress - 0.65) < 0.0001)
    // The recognizer failed: the coarse pass shows its own stage, and the bar does not go back.
    service.updateProgress(for: .alignment(.searching(0)))
    #expect(latest?.stage == "Aligning chapters")
    #expect(abs(service.progress - 0.65) < 0.0001)
    service.updateProgress(for: .alignment(.searching(0.25)))
    #expect(latest?.stagePercent == 25)
    service.updateProgress(for: .alignment(.refining(0)))
    #expect(latest?.stagePercent == 0)
    service.updateProgress(for: .alignment(.refining(0.5)))
    #expect(latest?.stagePercent == 50)
}
