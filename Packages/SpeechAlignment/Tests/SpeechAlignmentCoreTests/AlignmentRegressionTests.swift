import Foundation
import Testing

@testable import SpeechAlignmentCore

@Test func directivesAndUTF16SurviveNormalization() throws {
    let input = """
        {skip: "00:03"}
        {ignore: "2-6"}
        🎧 **Don’t** miss bbclearningenglish.com
        """
    let transcript = try AlignmentTranscript.prepare(markdown: input)
    #expect(transcript.skipSeconds == 3)
    #expect(try transcript.alignmentIgnoreRanges(tempo: 2) == [AlignmentTimeRange(start: 1, end: 3)])
    let text = transcript.displayText as NSString
    #expect(
        transcript.displayWordRanges.map { text.substring(with: $0) } == ["Don’t", "miss", "bbclearningenglish.com"])
}

@Test func checkpointedPathMatchesFullAcrossBlockBoundaries() throws {
    func matrix(_ values: [Float]) -> FeatureMatrix {
        FeatureMatrix(coefficients: values.flatMap { [0, $0] }, frameCount: values.count, dimension: 2)
    }
    let a = matrix([1, 2, 4, 5, 6, 7, 8, 9, 10])
    let b = matrix([1, 1, 2, 4, 4, 5, 6, 7, 8, 9, 10])
    for midpoint in [false, true] {
        func path(_ mode: String) throws -> [Int] {
            try alignDTW(a, b, radius: 3, blockRows: 3, midpointPath: midpoint, memoryMode: mode, progress: { _ in })
        }
        #expect(try path("checkpointed") == path("full"))
    }
}

@Test func transcriptImportDetectsByteOrderAndStripsBOM() throws {
    let value = "{title: \"The book\"}\nFirst page"
    for (encoding, bom) in [
        (String.Encoding.utf8, Data([0xef, 0xbb, 0xbf])),
        (.utf16LittleEndian, Data([0xff, 0xfe])),
        (.utf16BigEndian, Data([0xfe, 0xff])),
    ] {
        let bytes = try #require(value.data(using: encoding))
        for data in [bytes, bom + bytes] {
            let decoded = try AlignmentTranscript.decode(data)
            #expect(decoded == value)
            #expect(try AlignmentTranscript.headerTitle(in: decoded) == "The book")
        }
    }
    #expect(throws: AlignmentError.self) {
        try AlignmentTranscript.decode(Data([0xff, 0xfe, 65, 0, 0, 0]))
    }
}

@Test func ambiguousTextIsNotReinterpretedAsUTF16() throws {
    for bytes in [
        Data([0x4e, 0, 0x4e, 0xba]), Data([0, 0x4e, 0xba, 0x4e]),
        Data("abc\0defg".utf8), Data("abc\0def".utf8), Data("a\0b\0".utf8),
    ] {
        #expect(throws: AlignmentError.self) { try AlignmentTranscript.decode(bytes) }
    }
}

@Test func multilingualTranscriptsKeepTheirOriginalCharacters() throws {
    for text in ["Привіт, світе!", "一人", "🎧", "Chapter One 🎧 一人"] {
        #expect(try AlignmentTranscript.decode(Data(text.utf8)) == text)
        for (encoding, bom) in [
            (String.Encoding.utf16LittleEndian, Data([0xff, 0xfe])),
            (.utf16BigEndian, Data([0xfe, 0xff])),
        ] {
            let bytes = try #require(text.data(using: encoding))
            #expect(try AlignmentTranscript.decode(bom + bytes) == text)
            if text.hasPrefix("Chapter") {
                #expect(try AlignmentTranscript.decode(bytes) == text)
            } else {
                #expect(throws: AlignmentError.self) { try AlignmentTranscript.decode(bytes) }
            }
        }
    }
}
