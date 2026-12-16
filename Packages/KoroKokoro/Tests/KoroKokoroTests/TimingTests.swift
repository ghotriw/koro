import Foundation
import Testing
@testable import KoroKokoro

private let vocab: [String: Int32] = ["a": 1, "b": 2, " ": 16, ".": 3, "ə": 4]

@Test func spacesAndPunctuationConsumeTimeWithoutShiftingTheFollowingWord() throws {
    let input = try TextChunk.split([.init("Café", "aə", ""), .init(".", ".", " "),
                                     .init("book", "b", "")], vocab: vocab)[0]
    #expect(input.ids == [0, 1, 4, 3, 16, 2, 0])
    let times = try input.timings(frames: [1, 2, 1, 1, 3, 2, 4], samples: 8400)
    #expect(times.map(\.text) == ["Café", ".", "book"])
    #expect(times.map(\.start) == [0.025, 0.1, 0.2])
    #expect(times.last?.end == 0.25)
    #expect(throws: (any Error).self) { try input.timings(frames: [1], samples: 600) }
}

@Test func durationModelNeverReceivesMoreThan128Tokens() throws {
    let words = (0..<240).map { TextChunk.Word(String($0), "ab", " ") }
    let parts = try TextChunk.split(words, vocab: vocab)
    #expect(parts.count > 1)
    #expect(parts.allSatisfy { $0.ids.count <= 128 && $0.ids.dropLast().last == 2 })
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
        try TextChunk.split([.init("long", String(repeating: "a", count: 127), "")], vocab: vocab)
    }
}


@Test func readsVoiceRowsAndRejectsTruncatedData() throws {
    let header = "{'descr': '<f4', 'fortran_order': False, 'shape': (510, 1, 256)}"
    var data = Data([0x93, 78, 85, 77, 80, 89, 1, 0, UInt8(header.utf8.count), 0])
    data.append(contentsOf: header.utf8)
    data.append(contentsOf: [0, 0, 128, 63])
    data.append(Data(count: (510 * 256 - 1) * 4))
    let floats = try VoiceTable.decode(data)
    #expect(floats.first == 1)
    #expect(floats.count == 510 * 256)
    data.removeLast()
    #expect(throws: CocoaError.self) { try VoiceTable.decode(data) }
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
