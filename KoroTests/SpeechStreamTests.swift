import AVFoundation
import Foundation
import MisakiKit
import Testing

@testable import Koro
@testable import KoroLibrary

struct SpeechStreamTests {
    @Test func aJumpStartsAtTheSentenceAndARefillContinuesInsideIt() throws {
        let prefix = "A café. "
        let text = prefix + "The boat passed the boat."
        let word = (text as NSString).range(of: "boat", options: .backwards).location
        #expect(try SpeechStart.word(word).offset(in: text) == prefix.utf16.count)
        #expect(try SpeechStart.resume(word).offset(in: text) == word)
    }

    @Test func thresholdsUseListeningTime() {
        #expect(SpeechStream.Lead(seconds: 120, rate: 2).needsRefill)
        #expect(!SpeechStream.Lead(seconds: 121, rate: 2).needsRefill)
        #expect(!SpeechStream.Lead(seconds: 239, rate: 2).full)
        #expect(SpeechStream.Lead(seconds: 240, rate: 2).full)
        #expect(SpeechStream.Lead(seconds: 120, rate: 1).full)
    }

    @Test func phononCommitsManyBuffersTogetherWithoutTimestamps() throws {
        let phrase = "🛶 café. "
        let text = String(repeating: phrase, count: 4)
        for index in 0..<4 {
            let offset = 17 + index * phrase.utf16.count
            let stream = SpeechStream(
                audio: { _ in },
                completed: { group in
                    #expect(group.source == offset..<(offset + phrase.utf16.count))
                    #expect(group.words.isEmpty)
                    #expect(group.frames == 0..<48)
                }, lead: { .init(seconds: 120, rate: 1) })
            let output = SpeechOutput(stream: stream, offset: offset)
            let groups = PhononEngine.Groups(text: String(text.dropFirst(index * phrase.count)), output: output)
            for _ in 0..<12 { groups.append([0, 1, 0, 1]) }
            #expect(output.end == offset)
            #expect(!groups.complete(0..<phrase.utf8.count))
            try groups.finish()
            #expect(output.end == offset + phrase.utf16.count)
        }
    }

    @Test func kokoroPassEndsSurviveNormalizationAndRepeatedRefills() throws {
        let g2p = try KokoroText.phonemizer(british: false, fallback: nil)
        let phrase = "“Café” at 6a.m.!Next time again "
        var rest = String(repeating: phrase, count: 100)
        for _ in 0..<5 {
            let normalized = KokoroText.normalize(rest)
            var source = KokoroSource(text: rest, normalized: normalized)
            let chunk = try #require(KokoroText.splitIntoParagraphs(normalized).first)
            let tokens = KokoroText.tokens(chunk, g2p: g2p)
            let ends = try source.ends(in: chunk, tokens: tokens)
            let pass = try #require(tokens.indices.first(where: { tokens[$0].text == "again" }))
            let end = ends[pass]
            #expect(
                (rest as NSString).substring(to: end).trimmingCharacters(in: .whitespaces) == String(phrase.dropLast()))
            rest = (rest as NSString).substring(from: end)
        }
    }

    @Test func fileConsumerPreservesSamplesAndTokensAcrossPasses() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".caf")
        defer { try? FileManager.default.removeItem(at: url) }
        let file = try SpeechOutput(url: url)
        let token = WordToken(word: "a", nsRange: NSRange(location: 0, length: 1), startTime: 0, endTime: 0.01)
        try file.append([0.5, -0.5])
        #expect(file.complete(to: 1, words: [token]))
        try file.append([0.25])
        #expect(file.complete(to: 2, words: []))
        #expect(file.finishFile().map(\.word) == ["a"])
        let audio = try AVAudioFile(forReading: url)
        #expect(audio.processingFormat.sampleRate == 24000)
        let pcm = try #require(AVAudioPCMBuffer(pcmFormat: audio.processingFormat, frameCapacity: 3))
        try audio.read(into: pcm)
        #expect(
            Array(UnsafeBufferPointer(start: pcm.floatChannelData![0], count: Int(pcm.frameLength))) == [
                0.5, -0.5, 0.25,
            ])
    }
}
