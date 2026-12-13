import AVFoundation
import CoreMedia

enum AudioDecodeProbe {
    static func run(_ url: URL) async -> String {
        var lines = ["[probe] \(url.lastPathComponent)"]
        do {
            let file = try AVAudioFile(forReading: url)
            let format = file.processingFormat
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4096)!
            try file.read(into: buffer, frameCount: 4096)
            lines.append("[AVAudioFile] OK; format=\(format); totalFrames=\(file.length); firstRead=\(buffer.frameLength)")
        } catch {
            lines.append("[AVAudioFile] FAILED; \(error.localizedDescription)")
        }

        do {
            let asset = AVURLAsset(url: url)
            guard let track = try await asset.loadTracks(withMediaType: .audio).first else {
                lines.append("[AVAssetReader] FAILED; no audio track")
                return lines.joined(separator: "\n")
            }
            let reader = try AVAssetReader(asset: asset)
            let settings: [String: Any] = [
                AVFormatIDKey: kAudioFormatLinearPCM,
                AVSampleRateKey: 16_000,
                AVNumberOfChannelsKey: 1,
                AVLinearPCMBitDepthKey: 32,
                AVLinearPCMIsFloatKey: true,
                AVLinearPCMIsNonInterleaved: false
            ]
            let output = AVAssetReaderTrackOutput(track: track, outputSettings: settings)
            guard reader.canAdd(output) else {
                lines.append("[AVAssetReader] FAILED; output cannot be added")
                return lines.joined(separator: "\n")
            }
            reader.add(output)
            guard reader.startReading() else {
                lines.append("[AVAssetReader] FAILED to start; \(reader.error?.localizedDescription ?? "unknown")")
                return lines.joined(separator: "\n")
            }
            var samples: Int64 = 0
            while let sample = output.copyNextSampleBuffer() {
                samples += Int64(CMSampleBufferGetNumSamples(sample))
            }
            if reader.status == .completed {
                lines.append(String(format: "[AVAssetReader] OK; decoded=%.3f s (%.0f samples at 16 kHz); assetDuration=%.3f s", Double(samples) / 16_000, Double(samples), try await track.load(.timeRange).duration.seconds))
            } else {
                lines.append("[AVAssetReader] FAILED; status=\(reader.status.rawValue); \(reader.error?.localizedDescription ?? "unknown")")
            }
        } catch {
            lines.append("[AVAssetReader] FAILED; \(error.localizedDescription)")
        }
        return lines.joined(separator: "\n")
    }
}
