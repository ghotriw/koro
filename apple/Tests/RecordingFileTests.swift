import AVFoundation
import KoroBindings
import Testing

@testable import Koro

/// Recordings with a click at the very start, at 2 s on the left, at 4 s on the right, and at the very end.
@Suite struct RecordingFileTests {
    private let folder = URL.temporaryDirectory.appending(path: UUID().uuidString)

    init() throws { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }

    enum Kind: String, CaseIterable { case wav, lc = "m4a", he = "he.m4a", opus = "caf", flac }

    @Test(arguments: Kind.allCases, [true, false])
    func nothingGetsLostAndEverySideStays(kind: Kind, isStereo: Bool) async throws {
        let from = try recording(kind)
        let (to, converter) = try await convert(from, format(64_000, isStereo: isStereo))
        #expect(abs(converter.seconds() - 6) < 0.01)
        let heard = try await sound(of: to)
        #expect(heard.count == (isStereo ? 2 : 1))
        #expect(abs(Double(heard[0].count) / 48_000 - 6) < 0.05)
        #expect(clicks(heard[0]).isNear(isStereo ? [0, 2, 5.99] : [0, 2, 4, 5.99]))
        if isStereo { #expect(clicks(heard[1]).isNear([0, 4, 5.99])) }
        #expect(try await kinds(to) == ["aac "])
    }

    @Test(arguments: [0.5, 0.8, 1.25, 2]) func theStartIsLeftOutAndTheTempoIsChanged(tempo: Double) async throws {
        let from = folder.appending(path: "beeps.wav")
        try write(from, rate: 44_100, channels: 1, seconds: 6) { _, second in beep(second, at: [0, 2, 4, 5.96]) }
        let (to, converter) = try await convert(from, format(tempo: tempo), skip: 1)
        #expect(abs(converter.seconds() - 5 / tempo) < 0.001)
        let heard = try await sound(of: to)
        #expect(abs(Double(heard[0].count) / 48_000 - 5 / tempo) < 0.05)
        let found = clicks(heard[0], apart: 0.2)
        #expect(found.isNear([1 / tempo, 3 / tempo, 4.96 / tempo], 0.06), "\(found)")
    }

    @Test func thePitchStays() async throws {
        let from = folder.appending(path: "tone.wav")
        try write(from, rate: 44_100, channels: 1, seconds: 4) { _, second in sin(Float(second * 440 * 2 * .pi)) * 0.5 }
        let heard = try await sound(of: try await convert(from, format(tempo: 1.5)).0)[0]
        let second = heard[24_000..<72_000]
        let waves = zip(second, second.dropFirst()).count { $0 < 0 && $1 >= 0 }
        #expect(abs(waves - 440) < 8)
    }

    @Test(arguments: [32_000, 48_000, 64_000, 96_000, 128_000, 192_000] as [UInt32], [true, false])
    func everyBitRateCanBeMade(bitRate: UInt32, isStereo: Bool) async throws {
        for rate in [22_050.0, 44_100, 96_000] {
            let from = folder.appending(path: "noise.wav")
            try write(from, rate: rate, channels: 2, seconds: 4) { _, _ in .random(in: -0.3...0.3) }
            let to = try await convert(from, format(bitRate, isStereo: isStereo)).0
            let asset = AVURLAsset(url: to)
            let track = try await asset.loadTracks(withMediaType: .audio)[0]
            let made = try await track.load(.estimatedDataRate)
            #expect(abs(made / Float(bitRate) - 1) < 0.15, "\(rate): \(made)")
            try FileManager.default.removeItem(at: to)
        }
    }

    @Test func whatFitsIsCopied() async throws {
        let mono = try await convert(try recording(.wav), format(64_000)).0
        let same = { (format: RecordingFormat, skip: Double) async throws in
            let to = try await convert(mono, format, skip: skip).0
            return try Data(contentsOf: to) == Data(contentsOf: mono)
        }
        #expect(try await same(format(64_000), 0))
        let (copy, converter) = try await convert(mono, format(192_000))
        #expect(try converter.copySize() == UInt64(Data(contentsOf: copy).count))
        #expect(try await convert(mono, format(64_000), skip: 1).1.copySize() == nil)
        // It would only lose.
        #expect(try await same(format(128_000, isStereo: true), 0))
        #expect(try await !same(format(64_000), 1))
        #expect(try await !same(format(64_000, tempo: 1.1), 0))
        // HE-AAC and two channels are no AAC-LC in mono, though small enough.
        for kind in [Kind.he, .lc] {
            let from = try recording(kind)
            let to = try await convert(from, format(192_000)).0
            #expect(try Data(contentsOf: to) != Data(contentsOf: from))
        }
    }

    /// The sound that the user took out is still in the file, and the aligner would hear it.
    @Test(arguments: [[0.0..<3.0], [3.0..<6.0], [0.0..<2.5, 3.5..<6.0]]) func whatWasCutOutStaysOut(parts: [Range<Double>]) async throws {
        let whole = AVURLAsset(url: try await convert(try recording(.wav), format()).0)
        let composition = AVMutableComposition()
        let track = try #require(composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid))
        let sound = try await whole.loadTracks(withMediaType: .audio)[0]
        for part in parts {
            let time = { CMTime(seconds: $0, preferredTimescale: 48_000) }
            try track.insertTimeRange(CMTimeRange(start: time(part.lowerBound), end: time(part.upperBound)), of: sound, at: composition.duration)
        }
        let from = folder.appending(path: "cut.mp4")
        try await #require(AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetPassthrough)).export(to: from, as: .mp4)
        let (to, converter) = try await convert(from, format())
        // The system leaves the packets out that a file of one part does not need, and then it can be copied.
        if parts.count > 1 { #expect(converter.copySize() == nil) }
        let length = parts.reduce(0) { $0 + $1.upperBound - $1.lowerBound }
        #expect(abs(converter.seconds() - length) < 0.05)
        var (before, expected) = (0.0, [Double]())
        for part in parts {
            expected += [0, 2, 4, 5.99].filter(part.contains).map { $0 - part.lowerBound + before }
            before += part.upperBound - part.lowerBound
        }
        let found = clicks(try await self.sound(of: to)[0])
        #expect(found.isNear(expected, 0.03), "\(found)")
    }

    /// Six seconds of sound, of which the file lets hear those from 3 to 5.5.
    @Test(.enabled(if: FileManager.default.fileExists(atPath: trimmed.path()))) func aTrimmedRecordingIsNotCopied() async throws {
        let (to, converter) = try await convert(Self.trimmed, format())
        #expect(converter.copySize() == nil)
        let heard = try await sound(of: to)[0]
        #expect(abs(Double(heard.count) / 48_000 - 2.5) < 0.05)
        #expect(clicks(heard).isNear([1]))
    }

    /// One of the recordings for the tests of Android; an iPhone does not have it.
    private static let trimmed = URL(filePath: #filePath).deletingLastPathComponent()
        .appending(path: "../../android/app/src/androidTest/assets/clicks-trimmed.m4a").standardizedFileURL

    /// A player can choose the other one.
    @Test func whatHasTwoRecordingsIsNotCopied() async throws {
        let composition = AVMutableComposition()
        let mono = AVURLAsset(url: try await convert(try recording(.wav), format()).0)
        for _ in 0..<2 {
            let track = try #require(composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid))
            let sound = try await mono.loadTracks(withMediaType: .audio)[0]
            try track.insertTimeRange(try await sound.load(.timeRange), of: sound, at: .zero)
        }
        let from = folder.appending(path: "two.mp4")
        try await #require(AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetPassthrough)).export(to: from, as: .mp4)
        #expect(try await AVURLAsset(url: from).loadTracks(withMediaType: .audio).count == 2)
        let to = try await convert(from, format()).0
        #expect(try await AVURLAsset(url: to).loadTracks(withMediaType: .audio).count == 1)
    }

    @Test func aLongRecordingComesInPiecesAndCanBeGivenUp() async throws {
        let from = folder.appending(path: "long.wav")
        try write(from, rate: 44_100, channels: 1, seconds: 10, times: 180) { _, _ in .random(in: -0.1...0.1) }
        let (source, target, format) = (path(from), path(folder.appending(path: "a.m4a")), format())
        let converter = try await blocking { try RecordingFile(source, target, Conversion(skip: 0, format: format)) }
        var last = 0.0
        for _ in 0..<3 {
            let start = ContinuousClock.now
            let done = try #require(try await blocking { try converter.step() })
            #expect(ContinuousClock.now - start < .seconds(1))
            #expect(done > last && done < 1)
            last = done
        }
        converter.cancel()
    }

    /// The system stops the reading of an app in the background.
    @Test(arguments: [1, 1.25]) func anInterruptedConversionGoesOn(tempo: Double) async throws {
        let from = folder.appending(path: "beeps.wav")
        // One every second.
        try write(from, rate: 44_100, channels: 1, seconds: 10, times: 3) { _, second in beep(second, at: [second.rounded(.down)]) }
        let to = folder.appending(path: "a.m4a")
        let (source, target, format) = (path(from), path(to), format(tempo: tempo))
        try await blocking {
            let converter = try RecordingFile(source, target, Conversion(skip: 0, format: format))
            // Interrupt between clicks, even on a slow runner. Restarting the time stretcher
            // during a click can change that click itself.
            for second in [8.5, 17.5] {
                let limit = second / tempo
                var progress = 0.0
                repeat {
                    progress = try #require(try converter.step(until: limit))
                } while progress < limit / converter.seconds()
                converter.interrupt()
            }
            while try converter.step() != nil {}
        }
        let heard = try await sound(of: to)[0]
        #expect(abs(Double(heard.count) / 48_000 - 30 / tempo) < 0.05)
        let found = clicks(heard, apart: 0.2)
        #expect(found.isNear((0..<30).map { Double($0) / tempo }, 0.03), "\(found.count)")
    }

    @Test func whatCannotBeConvertedSaysWhy() async throws {
        let text = folder.appending(path: "a.mp3")
        try Data("no sound".utf8).write(to: text)
        let tools = SystemTools(folder: folder) { _, _ in }
        let (source, conversion) = (path(text), Conversion(skip: 0, format: format()))
        await #expect(throws: EncoderError.self) {
            try await blocking { try tools.converter(from: source, to: "/nowhere/a.m4a", conversion: conversion) }
        }
        await #expect(throws: EncoderError.self) { try await convert(try recording(.wav), format(), skip: 6) }
    }

    // MARK: - Recordings

    private func format(_ bitRate: UInt32 = 64_000, isStereo: Bool = false, tempo: Double = 1) -> RecordingFormat {
        RecordingFormat(tempo: tempo, bitRate: bitRate, isStereo: isStereo)
    }

    private func path(_ url: URL) -> String { url.path(percentEncoded: false) }

    private func convert(_ from: URL, _ format: RecordingFormat, skip: Double = 0) async throws -> (URL, any RecordingConverter) {
        let to = folder.appending(path: "\(UUID().uuidString).m4a")
        let tools = SystemTools(folder: folder) { _, _ in }
        let (source, target) = (path(from), path(to))
        // It blocks its thread, which none of Swift's own may do: the conversion needs one of them.
        let converter = try await blocking {
            let converter = try tools.converter(from: source, to: target, conversion: Conversion(skip: skip, format: format))
            while try converter.step() != nil {}
            return converter
        }
        return (to, converter)
    }

    /// The change of the tempo looks for a pitch, as speech has it. In silence with clicks it finds any, and leaves out a click or moves it.
    private func beep(_ second: Double, at starts: [Double]) -> Float {
        let isLoud = starts.contains { (0..<0.03).contains(second - $0) }
        return sin(Float(second * 200 * 2 * .pi)) * 0.05 + (isLoud ? sin(Float(second * 1_000 * 2 * .pi)) * 0.8 : 0)
    }

    private func recording(_ kind: Kind) throws -> URL {
        let url = folder.appending(path: "\(UUID().uuidString).\(kind.rawValue)")
        let format: [String: Any] =
            switch kind {
            case .wav: [AVFormatIDKey: kAudioFormatLinearPCM]
            case .lc: [AVFormatIDKey: kAudioFormatMPEG4AAC, AVEncoderBitRateKey: 128_000]
            case .he: [AVFormatIDKey: kAudioFormatMPEG4AAC_HE, AVEncoderBitRateKey: 48_000]
            case .opus: [AVFormatIDKey: kAudioFormatOpus]
            case .flac: [AVFormatIDKey: kAudioFormatFLAC]
            }
        try write(url, rate: 48_000, channels: 2, seconds: 6, format) { channel, second in
            let clicks = channel == 0 ? [0, 2, 5.99] : [0, 4, 5.99]
            guard let click = clicks.first(where: { (0..<0.002).contains(second - $0) }) else { return 0 }
            return sin(Float((second - click) * 3_000 * 2 * .pi)) * 0.8
        }
        return url
    }

    private func write(
        _ url: URL, rate: Double, channels: Int, seconds: Double, _ format: [String: Any] = [:], times: Int = 1, sound: (Int, Double) -> Float
    ) throws {
        let settings = [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: rate, AVNumberOfChannelsKey: channels] as [String: Any]
        let file = try AVAudioFile(forWriting: url, settings: settings.merging(format) { $1 })
        let count = Int(rate * seconds)
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(count)))
        buffer.frameLength = AVAudioFrameCount(count)
        for channel in 0..<channels {
            let samples = buffer.floatChannelData![channel]
            for at in 0..<count { samples[at] = sound(channel, Double(at) / rate) }
        }
        for _ in 0..<times { try file.write(from: buffer) }
        file.close()
    }

    /// The channels as the player of the system hears them, 48,000 samples a second.
    private func sound(of url: URL) async throws -> [[Float]] {
        let asset = AVURLAsset(url: url)
        let track = try await asset.loadTracks(withMediaType: .audio)[0]
        let channels = Int(try await track.load(.formatDescriptions)[0].audioStreamBasicDescription!.mChannelsPerFrame)
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(
            track: track,
            outputSettings: [
                AVFormatIDKey: kAudioFormatLinearPCM, AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true, AVLinearPCMIsNonInterleaved: false,
                AVLinearPCMIsBigEndianKey: false, AVSampleRateKey: 48_000,
            ])
        let provider = reader.outputProvider(for: output)
        try reader.start()
        var data = Data()
        while let sample = try await provider.next() {
            try sample.withUnsafeSampleBuffer { buffer in
                if let block = buffer.dataBuffer { data += try block.dataBytes() }
            }
        }
        let all = data.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
        return (0..<channels).map { channel in stride(from: channel, to: all.count, by: channels).map { all[$0] } }
    }

    /// The seconds at which something begins to be heard after silence.
    private func clicks(_ samples: [Float], apart: Double = 0.1) -> [Double] {
        var (result, last) = ([Double](), -Double.infinity)
        for (at, sample) in samples.enumerated() where abs(sample) > 0.15 {
            let second = Double(at) / 48_000
            if second - last > apart { result.append(second) }
            last = second
        }
        return result
    }

    private func kinds(_ url: URL) async throws -> [String] {
        let asset = AVURLAsset(url: url)
        let track = try await asset.loadTracks(withMediaType: .audio)[0]
        return try await track.load(.formatDescriptions)[0].audioFormatList.map { format in
            withUnsafeBytes(of: format.mASBD.mFormatID.bigEndian) { String(decoding: $0, as: UTF8.self) }
        }
    }
}

extension [Double] {
    fileprivate func isNear(_ others: [Double], _ most: Double = 0.003) -> Bool {
        count == others.count && zip(self, others).allSatisfy { abs($0 - $1) < most }
    }
}
