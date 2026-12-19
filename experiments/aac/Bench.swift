import AVFoundation
import Foundation

@main
struct Bench {
    static func write(_ src: URL, _ dst: URL, mode: String) throws {
        let input = try AVAudioFile(forReading: src)
        let format = input.processingFormat
        let mono = mode == "mono"
        let quality: AVAudioQuality = mode == "medium" ? .medium : .high
        let output = try AVAudioFile(
            forWriting: dst,
            settings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: format.sampleRate,
                AVNumberOfChannelsKey: mono ? 1 : Int(format.channelCount),
                AVEncoderBitRateKey: 96000,
                AVEncoderAudioQualityKey: quality.rawValue,
            ])
        defer { output.close() }
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 32768)!
        let mixed = AVAudioPCMBuffer(pcmFormat: output.processingFormat, frameCapacity: buffer.frameCapacity)!
        while input.framePosition < input.length {
            let remaining = input.length - input.framePosition
            try input.read(into: buffer, frameCount: AVAudioFrameCount(min(32768, remaining)))
            if buffer.frameLength == 0 { break }
            if mono {
                let data = buffer.floatChannelData!
                mixed.frameLength = buffer.frameLength
                let samples = mixed.floatChannelData![0]
                for i in 0..<Int(buffer.frameLength) {
                    samples[i] = (data[0][i] + data[1][i]) * 0.5
                }
            }
            try output.write(from: mono ? mixed : buffer)
        }
    }

    static func main() async throws {
        let folder = URL(fileURLWithPath: "outputs")
        var csv = "id,mode,seconds,duration,bytes,channels,rate\n"
        var failed = false
        let inputs = try CommandLine.arguments.dropFirst().map { path in
            let url = URL(fileURLWithPath: path)
            let file = try AVAudioFile(forReading: url)
            guard file.processingFormat.channelCount == 2 else { throw CocoaError(.fileReadUnsupportedScheme) }
            return (url, Double(file.length) / file.processingFormat.sampleRate)
        }.sorted { $0.1 < $1.1 }
        let names = try JSONEncoder().encode(inputs.map { $0.0.lastPathComponent })
        let script = "const sources = " + String(decoding: names, as: UTF8.self)
        try script.write(to: folder.appendingPathComponent("inputs.js"), atomically: true, encoding: .utf8)
        for (id, item) in inputs.enumerated() {
            let (src, duration) = item
            print(id, src.lastPathComponent, duration)
            for mode in ["koro", "direct", "export", "file", "medium", "mono"] {
                let dst = folder.appendingPathComponent("\(id)-\(mode).m4a")
                if FileManager.default.fileExists(atPath: dst.path) { try FileManager.default.removeItem(at: dst) }
                do {
                    let start = ProcessInfo.processInfo.systemUptime
                    switch mode {
                    case "koro":
                        try await AlignmentAudioPreparation.prepare(sourceURL: src, finalAudioURL: dst)
                    case "direct":
                        try await AudioConverter.convert(inputURL: src, outputURL: dst, profile: .audiobook)
                    case "export":
                        let session = AVAssetExportSession(
                            asset: AVURLAsset(url: src), presetName: AVAssetExportPresetAppleM4A)!
                        try await session.export(to: dst, as: .m4a)
                    default:
                        try write(src, dst, mode: mode)
                    }
                    let elapsed = ProcessInfo.processInfo.systemUptime - start
                    let result = try AVAudioFile(forReading: dst)
                    let rate = result.processingFormat.sampleRate
                    let seconds = Double(result.length) / rate
                    let size = try dst.resourceValues(forKeys: [.fileSizeKey]).fileSize!
                    let line =
                        "\(id),\(mode),\(elapsed),\(seconds),\(size),\(result.processingFormat.channelCount),\(rate)"
                    print(line)
                    csv += line + "\n"
                    try csv.write(to: folder.appendingPathComponent("results.csv"), atomically: true, encoding: .utf8)
                    if abs(seconds - duration) > 0.25 {
                        print("Check duration")
                        failed = true
                    }
                } catch {
                    print(mode, error as NSError)
                    failed = true
                }
                fflush(stdout)
            }
        }
        if failed { exit(1) }
    }
}
