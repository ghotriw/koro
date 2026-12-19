@preconcurrency import AVFoundation
import CoreMedia
import Foundation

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

/// Shared AAC encoder for Kokoro output and imported audiobooks.
public enum AudioConverter {
    public enum Profile: Sendable, Equatable {
        /// Kept byte-for-byte equivalent in settings to Koro's existing Kokoro encoder.
        case kokoroSpeech
        /// Keeps the source sample rate and channel count when the AAC encoder supports them.
        case audiobook
    }

    public static func copyIfCompatibleAACM4A(from sourceURL: URL, to destinationURL: URL) async throws -> Bool {
        guard sourceURL.pathExtension.lowercased() == "m4a" else { return false }
        let asset = AVURLAsset(url: sourceURL)
        guard let track = try await asset.loadTracks(withMediaType: .audio).first,
            let description = try await track.load(.formatDescriptions).first,
            let stream = CMAudioFormatDescriptionGetStreamBasicDescription(description)?.pointee,
            stream.mFormatID == kAudioFormatMPEG4AAC
        else { return false }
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
        inputURL: URL, outputURL: URL, profile: Profile,
        cancellationCheck: @escaping @Sendable () -> Bool = { false },
        progress: (@Sendable (Double) -> Void)? = nil
    ) async throws {
        try await encode(
            asset: AVURLAsset(url: inputURL), outputURL: outputURL, profile: profile,
            cancellationCheck: cancellationCheck, progress: progress)
    }

    /// Encodes an asset or edited composition. Supplying an audio mix preserves muted ignore ranges.
    public static func encode(
        asset: AVAsset, audioMix: AVAudioMix? = nil, outputURL: URL,
        profile: Profile,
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
            sampleRate = stream.mSampleRate > 0 ? stream.mSampleRate : 44_100
            channelCount = max(1, Int(stream.mChannelsPerFrame))
            bitRate = 96_000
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
        let readerSettings: [String: Any] = [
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
        guard reader.startReading() else {
            throw reader.error ?? EncodingFailure("Could not start audio decoder")
        }
        guard writer.startWriting() else {
            reader.cancelReading()
            throw writer.error ?? EncodingFailure("Could not start AAC encoder")
        }
        writer.startSession(atSourceTime: .zero)

        let reporter = ProgressReporter(total: totalSeconds, report: progress)
        let session = ConversionSession(
            reader: reader, readerOutput: readerOutput,
            writer: writer, writerInput: writerInput)
        do {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                let completion = ConversionCompletion(continuation)
                session.writerInput.requestMediaDataWhenReady(on: DispatchQueue(label: "com.koro.audio-converter")) {
                    while session.writerInput.isReadyForMoreMediaData {
                        if cancellationCheck() {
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
        } catch {
            try? FileManager.default.removeItem(at: outputURL)
            throw error
        }
        guard FileManager.default.fileExists(atPath: outputURL.path) else {
            throw EncodingFailure("AAC encoder produced no output")
        }
    }
}
