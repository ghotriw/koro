@preconcurrency import AVFoundation
import Foundation
import KoroAlignment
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

@Test(arguments: AlignmentEncoding.Codec.allCases, [true, false])
func alignedAudioUsesSelectedCodecAndChannels(codec: AlignmentEncoding.Codec, stereo: Bool) async throws {
    let directory = try scratch()
    defer { try? FileManager.default.removeItem(at: directory) }
    let input = try silence(seconds: 6, in: directory, stereo: true)
    let output = directory.appending(path: "book").appendingPathExtension(codec.fileExtension)
    try await AlignmentAudioPreparation.prepare(
        sourceURL: input, finalAudioURL: output,
        encoding: .init(codec: codec, kbps: codec.defaultBitrate, stereo: stereo), skipSeconds: 1, tempo: 1.25)
    let file = try AVAudioFile(forReading: output)
    #expect(file.fileFormat.channelCount == (stereo ? 2 : 1))
    #expect(
        file.fileFormat.streamDescription.pointee.mFormatID == (codec == .aac ? kAudioFormatMPEG4AAC : kAudioFormatOpus)
    )
    let asset = AVURLAsset(url: output)
    #expect(try await asset.load(.isPlayable))
    #expect(abs(try await asset.load(.duration).seconds - 4) < 0.05)
}

@Test(arguments: [32, 48, 192])
func aacSupportsLowBitrateStereoAndHighBitrateMono(kbps: Int) async throws {
    let directory = try scratch()
    defer { try? FileManager.default.removeItem(at: directory) }
    let input = try silence(seconds: 2, in: directory, stereo: kbps < 64)
    let output = directory.appending(path: "book.m4a")
    try await AlignmentAudioPreparation.prepare(
        sourceURL: input, finalAudioURL: output,
        encoding: .init(codec: .aac, kbps: kbps, stereo: true))
    let file = try AVAudioFile(forReading: output)
    #expect(file.fileFormat.channelCount == (kbps < 64 ? 2 : 1))
}

@Test func cancelledOpusEncodingRemovesPartialAudio() async throws {
    let directory = try scratch()
    defer { try? FileManager.default.removeItem(at: directory) }
    let input = try silence(seconds: 4, in: directory)
    let output = directory.appending(path: "book.caf")
    let asked = Counter()
    await #expect(throws: CancellationError.self) {
        try await AlignmentAudioPreparation.prepare(
            sourceURL: input, finalAudioURL: output,
            encoding: .init(codec: .opus, kbps: 32, stereo: false), cancellationCheck: { asked.next() >= 3 })
    }
    #expect(!FileManager.default.fileExists(atPath: output.path))
}

@Test(arguments: AlignmentEncoding.Codec.allCases)
func cancellingTheSwiftTaskStopsTheEncoderOnItsDispatchQueue(codec: AlignmentEncoding.Codec) async throws {
    let directory = try scratch()
    defer { try? FileManager.default.removeItem(at: directory) }
    let input = try silence(seconds: 60, in: directory)
    let output = directory.appending(path: "book").appendingPathExtension(codec.fileExtension)
    let (updates, continuation) = AsyncStream<Void>.makeStream()
    let task = Task {
        defer { continuation.finish() }
        try await AlignmentAudioPreparation.prepare(
            sourceURL: input, finalAudioURL: output,
            encoding: .init(codec: codec, kbps: codec.defaultBitrate, stereo: false),
            progress: { fraction in
                if fraction < 1 {
                    #expect(withUnsafeCurrentTask { $0 == nil })
                    continuation.yield()
                }
            })
    }
    for await _ in updates {
        task.cancel()
        break
    }
    await #expect(throws: CancellationError.self) { try await task.value }
    #expect(!FileManager.default.fileExists(atPath: output.path))
}
