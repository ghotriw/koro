import ESpeakBridge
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

    /// The path is longer than 200 bytes in DerivedData, in LiveContainer and for an app opened from quarantine.
    @Test func speechDataIsFoundUnderALongPath() throws {
        let framework = try #require(Bundle(identifier: "com.kokoro.espeakng"))
        let data = try #require(framework.url(forResource: "espeak-ng-data", withExtension: "bundle"))
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let nested = folder.appendingPathComponent(String(repeating: "d", count: 200))
            .appendingPathComponent(String(repeating: "e", count: 200))
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let link = nested.appendingPathComponent("espeak-ng-data.bundle")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: data)

        var message = [CChar](repeating: 0, count: 256)
        let result = koro_espeak_synthesize(
            "Hello", "en-us", link.path, folder.appendingPathComponent("reference.wav").path,
            folder.appendingPathComponent("events.tsv").path, &message, message.count)
        #expect(result == 0, "\(String(cString: message))")
    }

    /// eSpeak-NG keeps the sample rate of an earlier run, which must not hide the error.
    @Test func missingSpeechDataIsAnErrorBetweenWorkingSyntheses() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let empty = folder.appendingPathComponent("espeak-ng-data.bundle")
        try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        for _ in 0..<2 {
            let reference = try ESpeakReferenceSynthesizer.synthesize(
                text: "Hello world.", directory: folder, cancellation: .init())
            #expect(!reference.wordMarks.isEmpty)

            var message = [CChar](repeating: 0, count: 256)
            let result = koro_espeak_synthesize(
                "Hello", "en-us", empty.path, folder.appendingPathComponent("missing.wav").path,
                folder.appendingPathComponent("missing.tsv").path, &message, message.count)
            #expect(result != 0)
            #expect(String(cString: message) == "eSpeak-NG initialization failed")
        }
    }
#endif
