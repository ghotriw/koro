@preconcurrency import AVFoundation
import Foundation
import SpeechAlignmentRuntime
import Testing

@testable import AudioProcessing

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    func next() -> Int {
        lock.lock()
        defer { lock.unlock() }
        value += 1
        return value
    }
}

private func silence(seconds: Double, in directory: URL, stereo: Bool = false) throws -> URL {
    let url = directory.appending(path: "silence.caf")
    let format = AVAudioFormat(standardFormatWithSampleRate: stereo ? 48_000 : 24_000, channels: stereo ? 2 : 1)!
    let file = try AVAudioFile(forWriting: url, settings: format.settings)
    let frames = AVAudioFrameCount(format.sampleRate * seconds)
    let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames)!
    buffer.frameLength = frames
    try file.write(from: buffer)
    return url
}

private func scratch() throws -> URL {
    let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

@Test func aCancelledConversionStopsEarlyThrowsAndLeavesNoFile() async throws {
    let directory = try scratch()
    defer { try? FileManager.default.removeItem(at: directory) }
    let input = try silence(seconds: 60, in: directory)
    let output = directory.appending(path: "out.m4a")
    // The encoder asks before every buffer; it is told to stop at the fifth.
    let asked = Counter()
    await #expect(throws: CancellationError.self) {
        try await AudioConverter.convert(
            inputURL: input, outputURL: output, profile: .kokoroSpeech,
            cancellationCheck: { asked.next() >= 5 })
    }
    // Asked a handful of times, not once for every buffer of the minute.
    #expect(asked.next() < 50)
    #expect(!FileManager.default.fileExists(atPath: output.path))
}

@Test func conversionReportsProgressUpToTheEnd() async throws {
    let directory = try scratch()
    defer { try? FileManager.default.removeItem(at: directory) }
    let input = try silence(seconds: 20, in: directory)
    let output = directory.appending(path: "out.m4a")
    let reported = Counter()
    try await AudioConverter.convert(
        inputURL: input, outputURL: output, profile: .kokoroSpeech,
        progress: { fraction in
            #expect(fraction >= 0 && fraction <= 1)
            _ = reported.next()
        })
    #expect(FileManager.default.fileExists(atPath: output.path))
    #expect(reported.next() > 2)
}

@Test func alignmentPreparationReportsIntermediateConversionProgress() async throws {
    let directory = try scratch()
    defer { try? FileManager.default.removeItem(at: directory) }
    let input = try silence(seconds: 20, in: directory, stereo: true)
    let reported = Counter()
    try await AlignmentAudioPreparation.prepare(
        sourceURL: input, finalAudioURL: directory.appending(path: "book.m4a"),
        skipSeconds: 2, tempo: 1.25,
        progress: { fraction in
            #expect((0...1).contains(fraction))
            if fraction > 0 && fraction < 1 { _ = reported.next() }
        })
    #expect(reported.next() > 2)
}
