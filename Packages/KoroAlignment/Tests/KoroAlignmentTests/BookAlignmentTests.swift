import AudioProcessing
import ForcedAlignment
import ForcedAlignmentESpeak
import Foundation
import KoroAlignment
import Testing

private struct Recognizer: SpeechRecognizer {
    let hear: @Sendable (URL) async throws -> [HeardWord]
    func recognize(
        _ audio: URL, progress: @escaping @Sendable (RecognitionProgress) -> Void
    ) async throws -> [HeardWord] { try await hear(audio) }
}

private func withFolder(_ body: (URL) async throws -> Void) async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    try await body(folder)
}

@Test func cancellationPrecedesOpeningTheInput() async throws {
    let transcript = try AlignmentTranscript.prepare(markdown: "Hello")
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let task = Task {
        withUnsafeCurrentTask { $0?.cancel() }
        _ = try await BookAlignment.run(
            source: folder.appendingPathComponent("missing.mp3"), transcript: transcript, directory: folder)
    }
    await #expect(throws: CancellationError.self) { try await task.value }
    #expect(!FileManager.default.fileExists(atPath: folder.path))
}

@Test func existingOutputIsProtected() async throws {
    try await withFolder { folder in
        let source = folder.appendingPathComponent("audio.m4a")
        let original = Data([1, 2, 3])
        try original.write(to: source)
        let transcript = try AlignmentTranscript.prepare(markdown: "Hello")
        await #expect(throws: BookAlignmentError.self) {
            try await BookAlignment.run(source: source, transcript: transcript, directory: folder)
        }
        #expect(try Data(contentsOf: source) == original)
    }
}

@Test func theRecognizerHearsThePreparedAudioAndOnlySpokenWordsAreTimed() async throws {
    try await withFolder { folder in
        let recording = folder.appendingPathComponent("recording")
        try FileManager.default.createDirectory(at: recording, withIntermediateDirectories: true)
        let speech = try await ESpeakSynthesizer().synthesize(
            "The old lighthouse keeper climbed the stairs and waited.", in: recording)
        let transcript = try AlignmentTranscript.prepare(
            markdown:
                "{title: \"T\"}\nThe **old** lighthouse keeper\n[A picture of him]\nclimbed the stairs and waited.")
        let (heard, continuation) = AsyncStream.makeStream(of: URL.self)
        let run = try await BookAlignment.run(
            source: speech.audio, transcript: transcript, directory: folder,
            encoding: AlignmentEncoding(codec: .aac, kbps: 64, stereo: false),
            recognizer: Recognizer {
                continuation.yield($0)
                return []
            })
        continuation.finish()
        #expect(await heard.reduce(into: []) { $0.append($1) } == [run.audioURL])
        #expect(run.audioURL == folder.appendingPathComponent("audio.m4a"))
        #expect(
            run.words.map(\.text) == [
                "The", "old", "lighthouse", "keeper", "climbed", "the", "stairs", "and", "waited",
            ])
        let shown = transcript.displayText as NSString
        #expect(run.words.allSatisfy { shown.substring(with: $0.range) == $0.text })
        // Only the audio and the recording stay: the caller's folder holds no leftovers.
        #expect(try Set(FileManager.default.contentsOfDirectory(atPath: folder.path)) == ["audio.m4a", "recording"])
    }
}

@Test func aTextTheVoiceSpellsOutIsRefusedWithTheLanguageNamed() async throws {
    try await withFolder { folder in
        let text = "Все люди рождаются свободными и равными в своём достоинстве и правах."
        let recording = folder.appendingPathComponent("recording")
        try FileManager.default.createDirectory(at: recording, withIntermediateDirectories: true)
        let speech = try await ESpeakSynthesizer().synthesize("Hello there, world.", in: recording)
        let error = await #expect(throws: BookAlignmentError.self) {
            try await BookAlignment.run(
                source: speech.audio, transcript: .prepare(renderedText: text), directory: folder,
                encoding: AlignmentEncoding(codec: .aac, kbps: 64, stereo: false))
        }
        #expect(error?.localizedDescription.contains("supports English only") == true)
    }
}
