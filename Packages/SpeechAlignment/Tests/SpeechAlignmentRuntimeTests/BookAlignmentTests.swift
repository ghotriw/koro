import Foundation
import SpeechAlignmentCore
import SpeechAlignmentRuntime
import Testing

@Test func cancellationPrecedesOpeningTheInput() async throws {
    let token = AlignmentCancellationToken()
    token.cancel()
    let transcript = try AlignmentTranscript.prepare(markdown: "Hello")
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    await #expect(throws: CancellationError.self) {
        try await BookAlignment.run(
            source: folder.appendingPathComponent("missing.mp3"),
            transcript: transcript, directory: folder, cancellation: token)
    }
    #expect(!FileManager.default.fileExists(atPath: folder.path))
}

@Test func existingOutputIsProtected() async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let source = folder.appendingPathComponent("audio.m4a")
    let original = Data([1, 2, 3])
    try original.write(to: source)
    let transcript = try AlignmentTranscript.prepare(markdown: "Hello")
    await #expect(throws: AlignmentError.self) {
        try await BookAlignment.run(source: source, transcript: transcript, directory: folder)
    }
    #expect(try Data(contentsOf: source) == original)
}

@Test func scalarPositionsBecomeUTF16RangesForWordsAndPhonemes() throws {
    let text = "🎧 Chapter One. Hello 🎧 world."
    let events = """
        1\t1\t1\t0\t
        7\t1\t0\t11\th
        1\t3\t7\t505\t
        1\t24\t5\t2367\t
        7\t24\t0\t2368\tw
        """
    let marks = try ESpeakReferenceSynthesizer.parseEvents(events, speechText: text)
    let display = text as NSString
    #expect(marks.words.map { display.substring(with: $0.range) } == ["🎧", "Chapter", "world"])
    #expect(marks.phonemes.map { display.substring(with: $0.range) } == ["🎧", "w"])
    #expect(marks.words[2].time == 2.367)
}

#if (os(iOS) || os(macOS)) && !targetEnvironment(macCatalyst)
    @Test func synthesisRecoversAfterCancellationAndMarksUnicodeWords() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        let token = AlignmentCancellationToken()
        let pending = Task.detached {
            _ = try ESpeakReferenceSynthesizer.synthesize(
                text: String(repeating: "A longer text for cancellation. ", count: 2000),
                directory: folder, cancellation: token)
        }
        let wav = folder.appendingPathComponent("reference.wav")
        var started = false
        for _ in 0..<1000 {
            let attributes = try? FileManager.default.attributesOfItem(atPath: wav.path)
            if let size = attributes?[.size] as? NSNumber, size.intValue > 44 {
                started = true
                break
            }
            try await Task.sleep(for: .milliseconds(2))
        }
        token.cancel()
        ESpeakReferenceSynthesizer.cancel()
        await #expect(throws: CancellationError.self) { try await pending.value }

        #expect(started)

        let text = "Hello 🎧 café world."
        let reference = try ESpeakReferenceSynthesizer.synthesize(
            text: text, directory: folder, cancellation: .init())
        let audio = try Data(contentsOf: reference.wavURL)
        #expect(audio.starts(with: "RIFF".utf8))
        #expect(audio.dropFirst(44).contains { $0 != 0 })
        let words = reference.wordMarks
        #expect(words.last?.range == (text as NSString).range(of: "world"))
        #expect(words.count >= 3)
        #expect(zip(words, words.dropFirst()).allSatisfy { $0.time <= $1.time })
        #expect(!reference.phonemeMarks.isEmpty)
    }
#endif
