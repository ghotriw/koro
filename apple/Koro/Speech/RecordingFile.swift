import AVFoundation
import KoroBindings

/// A recording of the user that becomes the audio of an entry: without its start, at its tempo, in AAC-LC. One that is so already is copied.
nonisolated final class RecordingFile: RecordingConverter, @unchecked Sendable {
    // Only the thread that does the work uses it.
    private enum Work {
        case copy(URL, URL, size: UInt64)
        case encode(Encoding)
    }
    private let work: Work
    private let length: Double

    init(_ from: String, _ to: String, _ conversion: Conversion) throws {
        let source = try waiting { try await Source(URL(filePath: from)) }
        let (skip, format) = (CMTime(seconds: conversion.skip, preferredTimescale: 48_000), conversion.format)
        let rest = source.range.duration - skip
        guard rest.isNumeric, rest > .zero else {
            throw EncoderError.Failed(reason: "The recording ends before the \(conversion.skip.formatted()) seconds that are left out at its start.")
        }
        length = rest.seconds / format.tempo
        let isPlain = conversion.skip == 0 && format.tempo == 1 && source.fits(format)
        work = isPlain ? .copy(source.url, URL(filePath: to), size: source.size) : .encode(try Encoding(source, skip, rest, format, to))
    }

    func seconds() -> Double { length }

    func copySize() -> UInt64? { if case .copy(_, _, let size) = work { size } else { nil } }

    func step() throws -> Double? { try step(until: .infinity) }

    /// Stop at a buffer boundary so tests can interrupt at a known point in the audio.
    func step(until seconds: Double) throws -> Double? {
        try told {
            switch work {
            case .copy(let from, let to, _):
                // At once, however long it is: both are in the folder of the library, and APFS copies no bytes.
                try FileManager.default.copyItem(at: from, to: to)
                return nil
            case .encode(let encoding):
                guard try waiting({ try await encoding.step(until: seconds) }) else { return nil }
                return min(encoding.seconds / length, 1)
            }
        }
    }

    func cancel() { if case .encode(let encoding) = work { encoding.cancel() } }

    /// As the system does to an app that it stops in the background.
    func interrupt() { if case .encode(let encoding) = work { encoding.interrupt() } }
}

/// The sound of a recording on its way into the final file.
private nonisolated final class Encoding: @unchecked Sendable {
    private typealias Sound = AVAssetReaderOutput.Provider<CMReadySampleBuffer<CMSampleBuffer.DynamicContent>>
    private let composition = AVMutableComposition()
    private let track: AVMutableCompositionTrack
    private let file: AACFile
    private let rate: Double
    private let channels: Int
    /// None before the first step and after an interruption.
    private var open: (reader: AVAssetReader, sound: Sound)?

    /// Seconds that are in the file.
    var seconds: Double { Double(file.count) / rate }

    init(_ source: Source, _ skip: CMTime, _ rest: CMTime, _ format: RecordingFormat, _ to: String) throws {
        guard let track = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)
        else { throw CocoaError(.featureUnsupported) }
        self.track = track
        try withExtendedLifetime(source) {
            try track.insertTimeRange(CMTimeRange(start: source.range.start + skip, duration: rest), of: source.track, at: .zero)
        }
        if format.tempo != 1 {
            track.scaleTimeRange(
                CMTimeRange(start: .zero, duration: rest), toDuration: CMTime(seconds: rest.seconds / format.tempo, preferredTimescale: 48_000))
        }
        channels = min(source.channels, format.isStereo ? 2 : 1)
        // The encoder wants a low rate for two channels in few bits.
        rate = channels == 2 && format.bitRate < 64_000 ? 24_000 : source.rate == 44_100 ? 44_100 : 48_000
        file = try AACFile(to, rate: rate, channels: channels, bitRate: Int(format.bitRate))
    }

    /// Converts for a while. False once the file is whole.
    func step(until limit: Double) async throws -> Bool {
        do {
            let sound = try open?.sound ?? start()
            let start = ContinuousClock.now
            while ContinuousClock.now - start < .milliseconds(300), seconds < limit {
                guard let piece = try await sound.next() else {
                    try file.finish()
                    return false
                }
                try piece.withUnsafeSampleBuffer { piece in
                    try file.append(piece.numSamples) { buffer in
                        try piece.copyPCMData(fromRange: 0..<piece.numSamples, into: buffer.mutableAudioBufferList)
                    }
                }
            }
        } catch let error as AVError where error.errorCode == -11_847 {
            // `AVErrorOperationInterrupted`, which the Mac does not know.
            // The system does this to an app it stops in the background. The next step goes on from here, unless the core gives up before.
            open = nil
            try await Task.sleep(for: .milliseconds(100))
        }
        return true
    }

    /// Reads from where the file ends.
    private func start() throws -> Sound {
        let output = AVAssetReaderTrackOutput(
            track: track,
            outputSettings: [
                AVFormatIDKey: kAudioFormatLinearPCM, AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true, AVLinearPCMIsBigEndianKey: false,
                AVLinearPCMIsNonInterleaved: true, AVSampleRateKey: rate, AVNumberOfChannelsKey: channels,
            ])
        output.audioTimePitchAlgorithm = .timeDomain
        let reader = try AVAssetReader(asset: composition)
        reader.timeRange = CMTimeRange(start: CMTime(value: CMTimeValue(file.count), timescale: CMTimeScale(rate)), duration: .positiveInfinity)
        let sound = reader.outputProvider(for: output)
        try reader.start()
        open = (reader, sound)
        return sound
    }

    func interrupt() {
        open?.reader.cancelReading()
        open = nil
    }

    func cancel() {
        interrupt()
        file.cancel()
    }
}

/// What the system says of a recording.
private nonisolated struct Source: @unchecked Sendable {
    let url: URL
    /// The track does not hold it.
    private let asset: AVURLAsset
    let track: AVAssetTrack
    let range: CMTimeRange
    let rate: Double
    let channels: Int
    let size: UInt64
    /// AAC-LC in an MP4 file, with nothing else to see or to leave out in it.
    private let isPlain: Bool
    private let bitRate: Float

    init(_ url: URL) async throws {
        // Without this the length of many an MP3 file is a guess, and its end gets lost.
        let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        guard let track = tracks.first,
            let format = try await track.load(.formatDescriptions).first, let sound = format.audioStreamBasicDescription
        else { throw EncoderError.Failed(reason: "The file has no sound that can be read.") }
        (self.url, self.asset, self.track) = (url, asset, track)
        range = try await track.load(.timeRange)
        (rate, channels) = (sound.mSampleRate, max(Int(sound.mChannelsPerFrame), 1))
        bitRate = try await track.load(.estimatedDataRate)
        let file = try FileHandle(forReadingFrom: url)
        let head = try file.read(upToCount: 12) ?? Data()
        size = try file.seekToEnd()
        // HE-AAC calls itself AAC here too, but has a second format in its list.
        let isLC = sound.mFormatID == kAudioFormatMPEG4AAC && format.audioFormatList.count == 1
        let isMP4 = head.dropFirst(4).prefix(4) == Data("ftyp".utf8) && head.suffix(4) != Data("qt  ".utf8)
        // What was cut out is still in the file, and the aligner would hear it.
        let segments = try await track.load(.segments)
        let last = track.makeSampleCursorAtLastSampleInDecodeOrder()
        let end = last.map { $0.presentationTimeStamp + $0.currentSampleDuration } ?? .zero
        let isWhole = segments.count == 1 && segments[0].timeMapping.source.start.seconds < 0.2 && segments[0].timeMapping.source.end.seconds > end.seconds - 0.2
        // A player can choose another recording than the one that is aligned.
        let isSoundAlone = tracks.count == 1 ? try await asset.loadTracks(withMediaType: .video).isEmpty : false
        isPlain = isLC && isMP4 && isWhole && isSoundAlone
    }

    /// Fewer bits or channels than wanted are no reason to encode it: it would only lose.
    func fits(_ format: RecordingFormat) -> Bool {
        isPlain && channels <= (format.isStereo ? 2 : 1) && bitRate > 0 && bitRate < Float(format.bitRate) + 1_000
    }
}

/// Blocks the thread, one of the core and never one of Swift's own, until the work is done.
private nonisolated func waiting<T>(_ work: @escaping @Sendable () async throws -> T) throws -> T {
    let done = DispatchSemaphore(value: 0)
    // Written once, before the signal.
    nonisolated(unsafe) var result: Result<T, any Error>?
    Task.detached(priority: .userInitiated) {
        do { result = .success(try await work()) } catch { result = .failure(error) }
        done.signal()
    }
    done.wait()
    return try result!.get()
}
