import Testing

@testable import Koro
@testable import KoroLibrary

/// Kokoro feeds G2P one piece at a time; TextChunk then splits pieces by phoneme count.
struct ParagraphSplittingTests {
    private func words(_ pieces: [String]) -> [Substring] {
        pieces.joined(separator: " ").split(whereSeparator: \.isWhitespace)
    }

    @Test func shortParagraphsStaySeparate() {
        #expect(KokoroText.splitIntoParagraphs("One.\n\n* * *\nTwo  \n") == ["One.", "* * *", "Two"])
    }

    @Test func longParagraphsBecomeWholeSentencesWithinTheLimit() {
        let sentence = "Mr. Smith met Dr. Jones at 5 p.m. on the hill, and they talked about nothing. "
        let text = String(repeating: sentence, count: 60)
        let pieces = KokoroText.splitIntoParagraphs(text)
        #expect(pieces.count > 1)
        #expect(pieces.allSatisfy { $0.count <= 2000 })
        // Abbreviations do not end a sentence, so every piece ends where a sentence does.
        #expect(pieces.allSatisfy { $0.hasSuffix("nothing.") })
        #expect(words(pieces) == text.split(whereSeparator: \.isWhitespace))
    }

    @Test func unpunctuatedTextIsCutAfterClauseMarks() {
        let text = (0..<3000).map { $0 % 37 == 36 ? "word\($0)," : "word\($0)" }.joined(separator: " ")
        let pieces = KokoroText.splitIntoParagraphs(text)
        #expect(pieces.allSatisfy { $0.count <= 2000 })
        #expect(pieces.dropLast().allSatisfy { $0.hasSuffix(",") })
        #expect(words(pieces) == text.split(whereSeparator: \.isWhitespace))
    }

    @Test func textWithoutClauseMarksIsCutAtSpaces() {
        let text = (0..<1000).map { "word\($0)" }.joined(separator: " ")
        let pieces = KokoroText.splitIntoParagraphs(text, maxPiece: 500)
        #expect(pieces.allSatisfy { $0.count <= 500 })
        #expect(words(pieces) == text.split(whereSeparator: \.isWhitespace))
    }

    @Test func aWordLongerThanTheLimitIsCutAtTheLimit() {
        #expect(
            KokoroText.boundedSentence(String(repeating: "x", count: 4500), maxPiece: 2000).map(\.count)
                == [2000, 2000, 500])
    }

    @Test func numbersAndTimesAreNotCutAtTheirPunctuation() {
        // Each piece is phonemized alone, so a cut inside "1,000" or "12:30" would change what is said.
        let text = (0..<400).map { $0 % 3 == 0 ? "at 12:30 we paid 1,000" : "word\($0)" }.joined(separator: " ")
        let pieces = KokoroText.splitIntoParagraphs(text, maxPiece: 300)
        #expect(pieces.allSatisfy { $0.count <= 300 })
        #expect(
            pieces.allSatisfy {
                !$0.hasSuffix("1,") && !$0.hasSuffix("12:") && !$0.hasPrefix("000") && !$0.hasPrefix("30 ")
            })
        #expect(words(pieces) == text.split(whereSeparator: \.isWhitespace))
    }

    @Test(.timeLimit(.minutes(1)))
    func aBookSizedTranscriptSplitsInLinearTime() {
        let text = (0..<200_000).map { "word\($0)" }.joined(separator: " ")  // about 2 MB, no punctuation
        let pieces = KokoroText.splitIntoParagraphs(text)
        #expect(pieces.allSatisfy { $0.count <= 2000 })
        #expect(pieces.count > 600)
    }
}
