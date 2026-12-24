import AVFoundation
import AudioProcessing
import Foundation

/// Creates the final trimmed/tempo-adjusted audio and, when requested, an
/// alignment-only copy with ignored source ranges muted.
public enum AlignmentAudioPreparation {
    public static func prepare(
        sourceURL: URL, finalAudioURL: URL,
        alignmentAudioURL: URL? = nil, encoding: AlignmentEncoding? = nil,
        skipSeconds: Double = 0, tempo: Double = 1,
        ignoreRanges: [AlignmentTimeRange] = [],
        progress: (@Sendable (Double) -> Void)? = nil,
        cancellationCheck: @escaping @Sendable () -> Bool = { Task.isCancelled }
    ) async throws {
        guard skipSeconds.isFinite, skipSeconds >= 0 else {
            throw BookAlignmentError.invalidInput("Audio skip must be finite and nonnegative")
        }
        guard tempo.isFinite, (0.5...2).contains(tempo) else {
            throw BookAlignmentError.invalidInput("Tempo must be between 0.5 and 2.0")
        }
        for range in ignoreRanges
        where !range.start.isFinite || !range.end.isFinite || range.start < 0 || range.end <= range.start {
            throw BookAlignmentError.invalidInput(
                "Audio ignore ranges must be finite, nonnegative, and have positive duration")
        }
        let protectedPaths = [sourceURL, finalAudioURL] + (alignmentAudioURL.map { [$0] } ?? [])
        let standardizedPaths = protectedPaths.map { $0.standardizedFileURL.path }
        guard Set(standardizedPaths).count == standardizedPaths.count else {
            throw BookAlignmentError.invalidInput(
                "Source, final audio, and alignment audio must use different file paths")
        }

        let asset = AVURLAsset(url: sourceURL)
        guard let sourceTrack = try await asset.loadTracks(withMediaType: .audio).first else {
            throw BookAlignmentError.invalidInput("Input audio has no audio track")
        }
        let timeRange = try await sourceTrack.load(.timeRange)
        let sourceStart = CMTime(seconds: skipSeconds, preferredTimescale: 600)
        let availableDuration = CMTimeSubtract(timeRange.duration, sourceStart)
        guard availableDuration.isNumeric, CMTimeGetSeconds(availableDuration) > 0 else {
            throw BookAlignmentError.invalidInput("Audio skip starts at or beyond the end of the file")
        }

        let composition = AVMutableComposition()
        guard
            let compositionTrack = composition.addMutableTrack(
                withMediaType: .audio,
                preferredTrackID: kCMPersistentTrackID_Invalid)
        else {
            throw BookAlignmentError.invalidInput("Could not create audio composition track")
        }
        let sourceRange = CMTimeRange(
            start: CMTimeAdd(timeRange.start, sourceStart),
            duration: availableDuration)
        try compositionTrack.insertTimeRange(sourceRange, of: sourceTrack, at: .zero)
        let outputDuration = CMTimeMultiplyByFloat64(availableDuration, multiplier: 1 / tempo)
        compositionTrack.scaleTimeRange(
            CMTimeRange(start: .zero, duration: availableDuration),
            toDuration: outputDuration)

        try await AudioConverter.encode(
            asset: composition, outputURL: finalAudioURL, profile: .audiobook, encoding: encoding,
            cancellationCheck: cancellationCheck, progress: progress)
        if let alignmentAudioURL, !ignoreRanges.isEmpty {
            let availableSeconds = CMTimeGetSeconds(availableDuration)
            let sortedRanges =
                ignoreRanges
                .map { AlignmentTimeRange(start: max(0, $0.start), end: min(availableSeconds, $0.end)) }
                .filter { $0.end > $0.start }
                .sorted { $0.start < $1.start }
            var mergedRanges = [AlignmentTimeRange]()
            for range in sortedRanges {
                if let last = mergedRanges.last, range.start <= last.end {
                    mergedRanges[mergedRanges.count - 1] = AlignmentTimeRange(
                        start: last.start, end: max(last.end, range.end))
                } else {
                    mergedRanges.append(range)
                }
            }
            let parameters = AVMutableAudioMixInputParameters(track: compositionTrack)
            parameters.setVolume(1, at: .zero)
            for range in mergedRanges {
                let start = min(CMTimeGetSeconds(outputDuration), range.start / tempo)
                let end = min(CMTimeGetSeconds(outputDuration), range.end / tempo)
                guard end > start else { continue }
                let startTime = CMTime(seconds: start, preferredTimescale: 600)
                let endTime = CMTime(seconds: end, preferredTimescale: 600)
                let fadeSeconds = min(0.001, (end - start) / 2)
                let fadeDuration = CMTime(seconds: fadeSeconds, preferredTimescale: 600)
                let fadeInEnd = CMTimeAdd(startTime, fadeDuration)
                let fadeOutStart = CMTimeSubtract(endTime, fadeDuration)
                parameters.setVolumeRamp(
                    fromStartVolume: 1, toEndVolume: 0,
                    timeRange: CMTimeRange(start: startTime, end: fadeInEnd))
                parameters.setVolume(0, at: fadeInEnd)
                parameters.setVolume(0, at: fadeOutStart)
                parameters.setVolumeRamp(
                    fromStartVolume: 0, toEndVolume: 1,
                    timeRange: CMTimeRange(start: fadeOutStart, end: endTime))
            }
            let mix = AVMutableAudioMix()
            mix.inputParameters = [parameters]
            try await AudioConverter.encode(
                asset: composition, audioMix: mix,
                outputURL: alignmentAudioURL, profile: .audiobook,
                cancellationCheck: cancellationCheck)
        }
    }
}
