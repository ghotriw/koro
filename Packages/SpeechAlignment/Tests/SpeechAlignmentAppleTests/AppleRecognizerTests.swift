import Foundation
import SpeechAlignment
import SpeechAlignmentESpeak
import Testing

@testable import SpeechAlignmentApple

private let english = Locale(identifier: "en-US")

private func englishIsReady() async -> Bool {
    guard #available(macOS 26, iOS 26, *) else { return false }
    return await AppleRecognizer(locale: english).readiness() == .ready
}

/// The model is the system's: these run only where it is installed already, and never download it.
@Suite(.serialized) struct AppleRecognizerTests {
    private func recording(of text: String, in folder: URL) async throws -> URL {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return try await ESpeakSynthesizer().synthesize(text, in: folder).audio
    }

    @available(macOS 26, iOS 26, *)
    @Test func aLanguageThatDoesNotExistIsRefused() async throws {
        let locale = Locale(identifier: "tlh")
        #expect(await AppleRecognizer(locale: locale).readiness() == .unsupported)
        await #expect(throws: AppleRecognizer.Failure.unsupported) {
            try await AppleRecognizer(locale: locale).recognize(URL(fileURLWithPath: "/nowhere")) { _ in }
        }
    }

    @Test(.enabled("the English model is not installed") { await englishIsReady() })
    @available(macOS 26, iOS 26, *) func wordsAreHeardInOrderAndInsideTheRecording() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let text = "The children walked slowly to the river. They sat under a tree and read a long book."
        let audio = try await recording(of: text, in: folder)
        let heard = try await AppleRecognizer(locale: english).recognize(audio) { _ in }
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
        let audio = try await recording(of: text, in: folder)
        let (progress, continuation) = AsyncStream.makeStream(of: Double.self)
        let task = Task {
            defer { continuation.finish() }
            return try await AppleRecognizer(locale: english).recognize(audio) {
                if case .listening(let share) = $0 { continuation.yield(share) }
            }
        }
        var last = 0.0
        for await share in progress {
            last = share
            task.cancel()
        }
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(last < 0.9)
    }
}
