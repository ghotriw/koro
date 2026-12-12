import AVFoundation
import CoreMedia
import Foundation

/// Creates the final trimmed/tempo-adjusted M4A and, when requested, an
/// alignment-only copy with ignored source ranges muted.
public enum AlignmentAudioPreparation {
    public static func prepare(sourceURL: URL, finalAudioURL: URL,
                               alignmentAudioURL: URL? = nil,
                               skipSeconds: Double = 0, tempo: Double = 1,
                               ignoreRanges: [AlignmentTimeRange] = []) throws {
        guard skipSeconds.isFinite, skipSeconds >= 0 else {
            throw AlignmentError.invalidInput("Audio skip must be finite and nonnegative")
        }
        guard tempo.isFinite, (0.5...2).contains(tempo) else {
            throw AlignmentError.invalidInput("Tempo must be between 0.5 and 2.0")
        }
        for range in ignoreRanges where !range.start.isFinite || !range.end.isFinite || range.start < 0 || range.end <= range.start {
            throw AlignmentError.invalidInput("Audio ignore ranges must be finite, nonnegative, and have positive duration")
        }
        let protectedPaths = [sourceURL, finalAudioURL] + (alignmentAudioURL.map { [$0] } ?? [])
        let standardizedPaths = protectedPaths.map { $0.standardizedFileURL.path }
        guard Set(standardizedPaths).count == standardizedPaths.count else {
            throw AlignmentError.invalidInput("Source, final audio, and alignment audio must use different file paths")
        }

        let asset = AVURLAsset(url: sourceURL)
        guard let sourceTrack = asset.tracks(withMediaType: .audio).first else {
            throw AlignmentError.invalidInput("Input audio has no audio track")
        }
        let sourceStart = CMTime(seconds: skipSeconds, preferredTimescale: 600)
        let availableDuration = CMTimeSubtract(sourceTrack.timeRange.duration, sourceStart)
        guard availableDuration.isNumeric, CMTimeGetSeconds(availableDuration) > 0 else {
            throw AlignmentError.invalidInput("Audio skip starts at or beyond the end of the file")
        }

        let composition = AVMutableComposition()
        guard let compositionTrack = composition.addMutableTrack(withMediaType: .audio,
                                                                  preferredTrackID: kCMPersistentTrackID_Invalid) else {
            throw AlignmentError.invalidInput("Could not create audio composition track")
        }
        let sourceRange = CMTimeRange(start: CMTimeAdd(sourceTrack.timeRange.start, sourceStart),
                                      duration: availableDuration)
        try compositionTrack.insertTimeRange(sourceRange, of: sourceTrack, at: .zero)
        let outputDuration = CMTimeMultiplyByFloat64(availableDuration, multiplier: 1 / tempo)
        compositionTrack.scaleTimeRange(CMTimeRange(start: .zero, duration: availableDuration),
                                        toDuration: outputDuration)

        try export(composition: composition, audioMix: nil, outputURL: finalAudioURL)
        if let alignmentAudioURL, !ignoreRanges.isEmpty {
            let availableSeconds = CMTimeGetSeconds(availableDuration)
            let sortedRanges = ignoreRanges
                .map { AlignmentTimeRange(start: max(0, $0.start), end: min(availableSeconds, $0.end)) }
                .filter { $0.end > $0.start }
                .sorted { $0.start < $1.start }
            var mergedRanges = [AlignmentTimeRange]()
            for range in sortedRanges {
                if let last = mergedRanges.last, range.start <= last.end {
                    mergedRanges[mergedRanges.count - 1] = AlignmentTimeRange(start: last.start, end: max(last.end, range.end))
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
                parameters.setVolumeRamp(fromStartVolume: 1, toEndVolume: 0,
                                         timeRange: CMTimeRange(start: startTime, end: fadeInEnd))
                parameters.setVolume(0, at: fadeInEnd)
                parameters.setVolume(0, at: fadeOutStart)
                parameters.setVolumeRamp(fromStartVolume: 0, toEndVolume: 1,
                                         timeRange: CMTimeRange(start: fadeOutStart, end: endTime))
            }
            let mix = AVMutableAudioMix()
            mix.inputParameters = [parameters]
            try export(composition: composition, audioMix: mix, outputURL: alignmentAudioURL)
        }
    }

    private static func export(composition: AVMutableComposition, audioMix: AVAudioMix?, outputURL: URL) throws {
        try FileManager.default.createDirectory(at: outputURL.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try? FileManager.default.removeItem(at: outputURL)
        guard let session = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetAppleM4A) else {
            throw AlignmentError.invalidInput("Could not create M4A export session")
        }
        session.outputURL = outputURL
        session.outputFileType = .m4a
        session.audioMix = audioMix
        session.audioTimePitchAlgorithm = .spectral

        let semaphore = DispatchSemaphore(value: 0)
        session.exportAsynchronously { semaphore.signal() }
        semaphore.wait()
        guard session.status == .completed else {
            try? FileManager.default.removeItem(at: outputURL)
            throw session.error ?? AlignmentError.invalidInput("M4A export failed (status: \(session.status.rawValue))")
        }
    }
}
