@preconcurrency import AVFoundation
import CoreMedia
import Foundation
import Synchronization

/// Exclusive access to the reader moves to the Opus queue until the continuation resumes.
private final class OpusSession: @unchecked Sendable {
    let reader: AVAssetReader
    let output: AVAssetReaderOutput
    let cancelled = Mutex(false)

    init(reader: AVAssetReader, output: AVAssetReaderOutput) {
        self.reader = reader
        self.output = output
    }
}

private final class CancelledFlag: Sendable {
    private let value = Mutex(false)
    var isSet: Bool { value.withLock { $0 } }
    func set() { value.withLock { $0 = true } }
}

private struct ConversionSession: @unchecked Sendable {
    let reader: AVAssetReader
    let readerOutput: AVAssetReaderOutput
    let writer: AVAssetWriter
    let writerInput: AVAssetWriterInput
}

private final class ConversionCompletion: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, Error>?

    init(_ continuation: CheckedContinuation<Void, Error>) {
        self.continuation = continuation
    }

    func finish(_ error: Error?) {
        lock.lock()
        let pending = continuation
        continuation = nil
        lock.unlock()
        if let error { pending?.resume(throwing: error) } else { pending?.resume() }
    }
}

/// Reports the encoder's position as a fraction of the source, once per percent.
private final class ProgressReporter: @unchecked Sendable {
    private let total: Double
    private let report: (@Sendable (Double) -> Void)?
    private var lastPercent = -1

    init(total: Double, report: (@Sendable (Double) -> Void)?) {
        self.total = total
        self.report = report
    }

    func written(until seconds: Double) {
        guard let report, total > 0, seconds.isFinite else { return }
        let percent = min(100, max(0, Int(seconds / total * 100)))
        guard percent > lastPercent else { return }
        lastPercent = percent
        report(Double(percent) / 100)
    }
}

private struct EncodingFailure: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

/// Shared encoder for Kokoro output and imported audiobooks.
public enum AudioConverter {
    public enum Profile: Sendable, Equatable {
        /// Kept byte-for-byte equivalent in settings to Koro's existing Kokoro encoder.
        case kokoroSpeech
        /// Keeps the source sample rate and channel count when the AAC encoder supports them.
        case audiobook
    }

    public static func copyIfCompatibleAACM4A(
        from sourceURL: URL, to destinationURL: URL, encoding: AlignmentEncoding? = nil
    ) async throws -> Bool {
        guard sourceURL.pathExtension.lowercased() == "m4a" else { return false }
        let asset = AVURLAsset(url: sourceURL)
        guard let track = try await asset.loadTracks(withMediaType: .audio).first,
            let description = try await track.load(.formatDescriptions).first,
            let stream = CMAudioFormatDescriptionGetStreamBasicDescription(description)?.pointee,
            stream.mFormatID == kAudioFormatMPEG4AAC
        else { return false }
        if let encoding {
            guard encoding.codec == .aac, stream.mChannelsPerFrame <= (encoding.stereo ? 2 : 1),
                abs(Double(try await track.load(.estimatedDataRate)) - Double(encoding.kbps * 1000)) < 1000
            else { return false }
        }
        try FileManager.default.createDirectory(
            at: destinationURL.deletingLastPathComponent(),
            withIntermediateDirectories: true)
        try? FileManager.default.removeItem(at: destinationURL)
        try FileManager.default.copyItem(at: sourceURL, to: destinationURL)
        return true
    }

    /// - Parameter progress: the fraction of the source's duration the encoder has written, from 0 to 1, called
    ///   from the encoder's queue at most once per percent.
    public static func convert(
        inputURL: URL, outputURL: URL, profile: Profile, encoding: AlignmentEncoding? = nil,
        cancellationCheck: @escaping @Sendable () -> Bool = { false },
        progress: (@Sendable (Double) -> Void)? = nil
    ) async throws {
        try await encode(
            asset: AVURLAsset(url: inputURL), outputURL: outputURL, profile: profile, encoding: encoding,
            cancellationCheck: cancellationCheck, progress: progress)
    }

    /// Encodes an asset or edited composition. Supplying an audio mix preserves muted ignore ranges.
    public static func encode(
        asset: AVAsset, audioMix: AVAudioMix? = nil, outputURL: URL,
        profile: Profile, encoding: AlignmentEncoding? = nil,
        cancellationCheck: @escaping @Sendable () -> Bool = { false },
        progress: (@Sendable (Double) -> Void)? = nil
    ) async throws {
        let totalSeconds = progress == nil ? 0 : ((try? await asset.load(.duration).seconds) ?? 0)
        guard let track = try await asset.loadTracks(withMediaType: .audio).first else {
            throw EncodingFailure("Input audio has no audio track")
        }
        guard let description = try await track.load(.formatDescriptions).first,
            let stream = CMAudioFormatDescriptionGetStreamBasicDescription(description)?.pointee
        else {
            throw EncodingFailure("Could not inspect source audio format")
        }

        let sampleRate: Double
        var channelCount: Int
        let bitRate: Int
        switch profile {
        case .kokoroSpeech:
            sampleRate = 24_000
            channelCount = 1
            bitRate = 64_000
        case .audiobook:
            channelCount = encoding?.stereo == false ? 1 : max(1, Int(stream.mChannelsPerFrame))
            bitRate = (encoding?.kbps ?? 96) * 1000
            // AAC-LC needs a lower sample rate for stereo below 64 kbps, and a higher
            // one for high-bitrate mono. AVAssetWriter.canApply alone accepts both.
            if let encoding, encoding.codec == .aac {
                channelCount = min(channelCount, 2)
                if channelCount == 2 && encoding.kbps < 64 {
                    sampleRate = 24_000
                } else {
                    sampleRate = stream.mSampleRate == 44_100 ? 44_100 : 48_000
                }
            } else {
                sampleRate = stream.mSampleRate > 0 ? stream.mSampleRate : 44_100
            }
        }

        func settings(channels: Int) -> [String: Any] {
            [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: sampleRate,
                AVNumberOfChannelsKey: channels,
                AVEncoderBitRateKey: bitRate,
                AVEncoderAudioQualityKey: AVAudioQuality.high.rawValue,
            ]
        }
        var readerSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ]

        try FileManager.default.createDirectory(
            at: outputURL.deletingLastPathComponent(),
            withIntermediateDirectories: true)
        try? FileManager.default.removeItem(at: outputURL)
        let opus = profile == .audiobook && encoding?.codec == .opus
        if opus {
            channelCount = min(channelCount, 2)
            readerSettings[AVSampleRateKey] = 48_000
            readerSettings[AVNumberOfChannelsKey] = channelCount
            readerSettings[AVLinearPCMBitDepthKey] = 32
            readerSettings[AVLinearPCMIsFloatKey] = true
            readerSettings[AVLinearPCMIsNonInterleaved] = true
        }
        let reader = try AVAssetReader(asset: asset)
        let readerOutput: AVAssetReaderOutput
        if let audioMix {
            let mixOutput = AVAssetReaderAudioMixOutput(audioTracks: [track], audioSettings: readerSettings)
            mixOutput.audioMix = audioMix
            if profile == .audiobook {
                mixOutput.audioTimePitchAlgorithm = .timeDomain
            }
            readerOutput = mixOutput
        } else {
            let trackOutput = AVAssetReaderTrackOutput(track: track, outputSettings: readerSettings)
            if profile == .audiobook {
                trackOutput.audioTimePitchAlgorithm = .timeDomain
            }
            readerOutput = trackOutput
        }
        guard reader.canAdd(readerOutput) else {
            throw EncodingFailure("Could not add source audio to decoder")
        }
        reader.add(readerOutput)
        let reporter = ProgressReporter(total: totalSeconds, report: progress)
        if opus {
            let session = OpusSession(reader: reader, output: readerOutput)
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                    DispatchQueue(label: "com.koro.opus-encoder", qos: .userInitiated).async { [channelCount] in
                        do {
                            try writeOpus(
                                reader: session.reader, output: session.output, url: outputURL, channels: channelCount,
                                bitRate: bitRate, reporter: reporter,
                                cancellationCheck: { session.cancelled.withLock { $0 } || cancellationCheck() })
                            continuation.resume()
                        } catch {
                            session.reader.cancelReading()
                            try? FileManager.default.removeItem(at: outputURL)
                            continuation.resume(throwing: error)
                        }
                    }
                }
            } onCancel: {
                // A GCD block has no current Swift task to query for cancellation.
                session.cancelled.withLock { $0 = true }
            }
            progress?(1)
            return
        }
        let cancelled = CancelledFlag()
        let writer = try AVAssetWriter(outputURL: outputURL, fileType: .m4a)
        var outputSettings = settings(channels: channelCount)
        if !writer.canApply(outputSettings: outputSettings, forMediaType: .audio), profile == .audiobook,
            channelCount > 2
        {
            channelCount = 2
            outputSettings = settings(channels: channelCount)
        }
        guard writer.canApply(outputSettings: outputSettings, forMediaType: .audio) else {
            throw EncodingFailure("AAC encoder does not support this source audio format")
        }
        let writerInput = AVAssetWriterInput(mediaType: .audio, outputSettings: outputSettings)
        writerInput.expectsMediaDataInRealTime = false
        guard writer.canAdd(writerInput) else {
            throw EncodingFailure("Could not add audio to AAC writer")
        }
        writer.add(writerInput)

        guard reader.startReading() else {
            throw reader.error ?? EncodingFailure("Could not start audio decoder")
        }
        guard writer.startWriting() else {
            reader.cancelReading()
            throw writer.error ?? EncodingFailure("Could not start AAC encoder")
        }
        writer.startSession(atSourceTime: .zero)

        let session = ConversionSession(
            reader: reader, readerOutput: readerOutput,
            writer: writer, writerInput: writerInput)
        do {
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                    let completion = ConversionCompletion(continuation)
                    session.writerInput.requestMediaDataWhenReady(on: DispatchQueue(label: "com.koro.audio-converter"))
                    {
                        while session.writerInput.isReadyForMoreMediaData {
                            if cancelled.isSet || cancellationCheck() {
                                session.reader.cancelReading()
                                session.writer.cancelWriting()
                                completion.finish(CancellationError())
                                return
                            }
                            if let sampleBuffer = session.readerOutput.copyNextSampleBuffer() {
                                reporter.written(until: CMSampleBufferGetPresentationTimeStamp(sampleBuffer).seconds)
                                guard session.writerInput.append(sampleBuffer) else {
                                    session.reader.cancelReading()
                                    session.writer.cancelWriting()
                                    completion.finish(session.writer.error ?? EncodingFailure("AAC encoding failed"))
                                    return
                                }
                            } else {
                                session.writerInput.markAsFinished()
                                if session.reader.status == .failed {
                                    session.writer.cancelWriting()
                                    completion.finish(session.reader.error ?? EncodingFailure("Audio decoding failed"))
                                } else {
                                    session.writer.finishWriting {
                                        if session.writer.status == .completed {
                                            completion.finish(nil)
                                        } else {
                                            completion.finish(
                                                session.writer.error ?? EncodingFailure("AAC encoding failed"))
                                        }
                                    }
                                }
                                return
                            }
                        }
                    }
                }
            } onCancel: {
                // The writer's queue has no current Swift task to query for cancellation.
                cancelled.set()
            }
        } catch {
            try? FileManager.default.removeItem(at: outputURL)
            throw error
        }
        guard FileManager.default.fileExists(atPath: outputURL.path) else {
            throw EncodingFailure("AAC encoder produced no output")
        }
    }

    private static func writeOpus(
        reader: AVAssetReader, output: AVAssetReaderOutput, url: URL, channels: Int,
        bitRate: Int, reporter: ProgressReporter, cancellationCheck: () -> Bool
    ) throws {
        let file = try AVAudioFile(
            forWriting: url,
            settings: [
                AVFormatIDKey: kAudioFormatOpus, AVSampleRateKey: 48_000,
                AVNumberOfChannelsKey: channels, AVEncoderBitRateKey: bitRate,
                AVEncoderBitRateStrategyKey: AVAudioBitRateStrategy_Constant,
            ])
        defer { file.close() }
        guard reader.startReading() else {
            throw reader.error ?? EncodingFailure("Could not start audio decoder")
        }
        while let sample = output.copyNextSampleBuffer() {
            if cancellationCheck() { throw CancellationError() }
            let frames = CMSampleBufferGetNumSamples(sample)
            guard frames > 0 else { continue }
            guard
                let buffer = AVAudioPCMBuffer(
                    pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(frames))
            else { throw EncodingFailure("Could not allocate Opus input buffer") }
            buffer.frameLength = AVAudioFrameCount(frames)
            let status = CMSampleBufferCopyPCMDataIntoAudioBufferList(
                sample, at: 0, frameCount: Int32(frames), into: buffer.mutableAudioBufferList)
            guard status == noErr else { throw EncodingFailure("Could not read Opus input (\(status))") }
            try file.write(from: buffer)
            reporter.written(until: sample.presentationTimeStamp.seconds)
        }
        guard reader.status == .completed else {
            throw reader.error ?? EncodingFailure("Audio decoding stopped unexpectedly")
        }
    }
}
