import AVFoundation
import Foundation
import Testing

@testable import KoroLibrary

enum TestAudio {
    /// One word timing per word of `text`, each sharing `duration` equally.
    static func evenWords(of text: String, duration: TimeInterval) -> [WordToken] {
        let ns = text as NSString
        var ranges: [NSRange] = []
        ns.enumerateSubstrings(in: NSRange(location: 0, length: ns.length), options: .byWords) { _, range, _, _ in
            ranges.append(range)
        }
        let share = duration / Double(max(ranges.count, 1))
        return ranges.enumerated().map { index, range in
            WordToken(
                word: ns.substring(with: range), nsRange: range, startTime: Double(index) * share,
                endTime: Double(index + 1) * share)
        }
    }

    static func silence(seconds: Int = 1) throws -> URL {
        let url = URL.temporaryDirectory.appending(path: "\(UUID().uuidString).caf")
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 8000, channels: 1))
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(8000 * seconds)))
        buffer.frameLength = AVAudioFrameCount(8000 * seconds)
        try AVAudioFile(forWriting: url, settings: format.settings).write(from: buffer)
        return url
    }
}
