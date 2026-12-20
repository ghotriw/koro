import Foundation
import Testing

@testable import KoroKokoro

private let vocab: [String: Int32] = ["a": 1, "b": 2, " ": 16, ".": 3, "ə": 4]

@Test func spacesAndPunctuationConsumeTimeWithoutShiftingTheFollowingWord() throws {
    let input = try TextChunk.split(
        [
            .init("Café", "aə", ""), .init(".", ".", " "),
            .init("book", "b", ""),
        ], vocab: vocab)[0]
    #expect(input.ids == [0, 1, 4, 3, 16, 2, 0])
    let times = try input.timings(frames: [1, 2, 1, 1, 3, 2, 4], samples: 8400)
    #expect(times.map(\.text) == ["Café", ".", "book"])
    #expect(times.map(\.start) == [0.025, 0.1, 0.2])
    #expect(times.last?.end == 0.25)
    #expect(throws: (any Error).self) { try input.timings(frames: [1], samples: 600) }
}

@Test func durationChunksReserveTwoTokensForBoundaries() throws {
    let words = (0..<240).map { TextChunk.Word(String($0), "ab", " ") }
    let parts = try TextChunk.split(words, vocab: vocab)
    #expect(parts.map { $0.ids.count } == [256, 256, 211])
    let shorter = try TextChunk.split(words, vocab: vocab, limit: 126)
    #expect(shorter.allSatisfy { $0.ids.count <= 128 })
    #expect(parts.allSatisfy { $0.ids.count <= 256 && $0.ids.dropLast().last == 2 })
    #expect(parts.flatMap { $0.spans.map(\.text) } == words.map(\.text))
}

@Test func voiceStyleUsesUnfilteredUnicodeScalarCount() throws {
    let part = try TextChunk.split([.init("é", "ə\u{301}", "")], vocab: vocab)[0]
    #expect(part.ids == [0, 4, 0])
    let voice = (0..<(510 * 256)).map { Float($0) }
    #expect(try part.style(from: voice).first == 256)
}

@Test func overlongWordsFailInsteadOfTruncating() {
    #expect(throws: TextChunk.Failure.self) {
        try TextChunk.split([.init("long", String(repeating: "a", count: 255), "")], vocab: vocab)
    }
}

@Test func bothAccentsShipEncoderAndDecoder() throws {
    for accent in ["us", "gb"] {
        for stage in ["encoder", "decoder"] {
            let url = try CoreMLVoice.pronunciationModels
                .appendingPathComponent("bart-\(accent)-\(stage)-fp32.aimodel/main.mlirb")
            #expect(FileManager.default.fileExists(atPath: url.path))
        }
    }
}

@Test func greyPinkStaysTogetherWhenOnlyGreyFits() throws {
    let words: [TextChunk.Word] = [
        .init("hour", String(repeating: "a", count: 193), ""), .init(",", ",", " "),
        .init("aloft", String(repeating: "a", count: 50), " "), .init("a", "a", " "),
        .init("grey", "aaaa", ""), .init("-", "—", ""), .init("pink", "bbbbb", " "),
        .init("sack", "aaa", ""),
    ]
    let parts = try TextChunk.split(words, vocab: vocab.merging([",": 5, "—": 6]) { a, _ in a })
    #expect(parts.map { $0.spans.map(\.text) } == [["hour", ","], ["aloft", "a", "grey-pink", "sack"]])
    let last = try #require(parts.last)
    #expect(!last.ids.contains(6))
    let span = try #require(last.spans.first { $0.text == "grey-pink" })
    #expect(Array(last.ids[span.tokenStart..<span.tokenEnd]) == [1, 1, 1, 1, 16, 2, 2, 2, 2, 2])
}

@Test func nonbreakingHyphensJoinButSpacedDashesStaySeparate() throws {
    let words: [TextChunk.Word] = [
        .init("well", "a", ""), .init("‑", "—", ""), .init("read", "b", " "),
        .init("-", "—", " "), .init("indeed", "a", ""),
    ]
    let parts = try TextChunk.split(words, vocab: ["a": 1, "b": 2, " ": 16, "—": 6], limit: 4)
    #expect(parts.flatMap { $0.spans.map(\.text) } == ["well‑read", "-", "indeed"])
}

@Test func passEndsIncludeJoinedCompoundsAndSilentTokens() throws {
    let words: [TextChunk.Word] = [
        .init("well", "a", "", sourceEnd: 4),
        .init("-", "—", "", sourceEnd: 5),
        .init("read", "b", " ", sourceEnd: 9),
        .init("*", "", " ", sourceEnd: 11),
        .init("again", "aaaa", "", sourceEnd: 17),
    ]
    let parts = try TextChunk.split(words, vocab: vocab, limit: 4)
    #expect(parts.map { $0.words.last?.sourceEnd } == [11, 17])
    #expect(parts.first?.words.first?.sourceEnd == 9)
    #expect(parts.first?.spans.last?.text == "well-read")
}
