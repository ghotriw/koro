import Foundation
import Testing
import SpeechAlignmentCore
import SpeechAlignmentRuntime

@Test func cancellationPrecedesOpeningTheInput() throws {
    let token = AlignmentCancellationToken()
    token.cancel()
    let transcript = try AlignmentTranscript.prepare(markdown: "Hello")
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    #expect(throws: CancellationError.self) {
        try BookAlignment.run(source: folder.appendingPathComponent("missing.mp3"),
                              transcript: transcript, directory: folder, cancellation: token)
    }
    #expect(!FileManager.default.fileExists(atPath: folder.path))
}

@Test func existingOutputIsProtected() throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let source = folder.appendingPathComponent("audio.m4a")
    let original = Data([1, 2, 3])
    try original.write(to: source)
    let transcript = try AlignmentTranscript.prepare(markdown: "Hello")
    #expect(throws: AlignmentError.self) {
        try BookAlignment.run(source: source, transcript: transcript, directory: folder)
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
