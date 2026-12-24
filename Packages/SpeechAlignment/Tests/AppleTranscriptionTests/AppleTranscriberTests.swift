import Foundation
import SpeechAlignmentCore
import SpeechAlignmentRuntime
import Testing

@testable import AppleTranscription

private let english = Locale(identifier: "en-US")

private let ignored: @Sendable (Double) -> Void = { _ in }

private func englishIsReady() async -> Bool {
    guard #available(macOS 26, iOS 26, *) else { return false }
    return await AppleTranscriber.readiness(for: english) == .ready
}

/// The model is the system's: these run only where it is installed already, and never download it.
@Suite(.serialized) struct AppleTranscriberTests {
    private func recording(of text: String, in folder: URL) throws -> ESpeakReference {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return try ESpeakReferenceSynthesizer.synthesize(text: text, directory: folder, cancellation: .init())
    }

    @available(macOS 26, iOS 26, *)
    @Test func aLanguageThatDoesNotExistIsRefused() async throws {
        let locale = Locale(identifier: "tlh")
        #expect(await AppleTranscriber.readiness(for: locale) == .unsupported)
        await #expect(throws: AppleTranscriber.Failure.unsupported) {
            try await AppleTranscriber.transcribe(URL(fileURLWithPath: "/nowhere"), locale: locale)
        }
    }

    @Test(.enabled("the English model is not installed") { await englishIsReady() })
    @available(macOS 26, iOS 26, *) func wordsAreHeardInOrderAndInsideTheRecording() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let text = "The children walked slowly to the river. They sat under a tree and read a long book."
        let audio = try recording(of: text, in: folder).wavURL
        let heard = try await AppleTranscriber.transcribe(audio, locale: english)
        let said = heard.map(\.text).joined().lowercased()
        #expect(said.contains("river") && said.contains("tree"))
        #expect(heard.allSatisfy { $0.start >= 0 && $0.end >= $0.start })
        #expect(zip(heard, heard.dropFirst()).allSatisfy { $0.start <= $1.start })
    }

    @Test(.enabled("the English model is not installed") { await englishIsReady() })
    @available(macOS 26, iOS 26, *) func cancellingStopsBeforeTheEnd() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        // About ten minutes of speech.
        let text = String(repeating: "The children walked slowly to the river and read a long book. ", count: 160)
        let audio = try recording(of: text, in: folder).wavURL
        let (progress, continuation) = AsyncStream.makeStream(of: Double.self)
        let task = Task {
            defer { continuation.finish() }
            return try await AppleTranscriber.transcribe(audio, locale: english) { continuation.yield($0) }
        }
        var last = 0.0
        for await share in progress {
            last = share
            task.cancel()
        }
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(last < 0.9)
    }

    @available(macOS 26, iOS 26, *)
    @Test func aDownloadThatStandsStillIsGivenUp() async throws {
        let began = ContinuousClock.now
        await #expect(throws: AppleTranscriber.Failure.downloadStalled) {
            try await AppleTranscriber.waitWhileMoving(patience: .milliseconds(200), progress: ignored) { report in
                report(0.4)
                // Ignores its cancellation, as a system call may.
                await withCheckedContinuation { continuation in
                    DispatchQueue.global().asyncAfter(deadline: .now() + 5) { continuation.resume() }
                }
            }
        }
        #expect(ContinuousClock.now - began < .seconds(4))
    }

    @available(macOS 26, iOS 26, *)
    @Test func aSlowDownloadThatMovesIsWaitedFor() async throws {
        let (shares, continuation) = AsyncStream.makeStream(of: Double.self)
        let collect: @Sendable (Double) -> Void = { continuation.yield($0) }
        try await AppleTranscriber.waitWhileMoving(
            patience: .milliseconds(600), progress: collect
        ) { report in
            for step in 1...10 {
                try await Task.sleep(for: .milliseconds(100))
                report(Double(step) / 10)
            }
        }
        continuation.finish()
        #expect(await shares.reduce(into: []) { $0.append($1) } == (1...10).map { Double($0) / 10 })
    }

    @available(macOS 26, iOS 26, *)
    @Test func cancellingLeavesTheDownloadAtOnce() async throws {
        let task = Task {
            try await AppleTranscriber.waitWhileMoving(patience: .seconds(60), progress: ignored) { _ in
                await withCheckedContinuation { continuation in
                    DispatchQueue.global().asyncAfter(deadline: .now() + 5) { continuation.resume() }
                }
            }
        }
        let began = ContinuousClock.now
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(ContinuousClock.now - began < .seconds(4))
    }
}
