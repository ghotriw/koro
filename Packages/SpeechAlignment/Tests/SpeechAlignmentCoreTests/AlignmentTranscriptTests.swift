import Foundation
import Testing
@testable import SpeechAlignmentCore

@Test func markdownRangesUseRenderedUTF16Coordinates() throws {
    let transcript = try AlignmentTranscript.prepare(markdown: "# Chapter\n\nПривіт, **світе**!\n")
    #expect(transcript.displayText == "# Chapter\n\nПривіт, світе!\n")
    #expect(transcript.displayMarkdown == "# Chapter\n\nПривіт, **світе**!\n")
    let display = transcript.displayText as NSString
    let mappedWords = transcript.displayWordRanges.map { display.substring(with: $0) }
    #expect(mappedWords == ["Chapter", "Привіт", "світе"])
}

@Test func unspokenContentStaysVisibleButIsExcludedFromSpeech() throws {
    let transcript = try AlignmentTranscript.prepare(markdown: "Before.\n{unspoken}\nread silently\n{endunspoken}\nAfter.")
    #expect(transcript.displayText.contains("read silently"))
    #expect(!transcript.speechText.contains("read silently"))
    #expect(transcript.displayWordRanges.map { (transcript.displayText as NSString).substring(with: $0) } == ["Before", "After"])
}

@Test func hyphenatedDisplayWordsKeepTheirOwnUTF16Ranges() throws {
    let transcript = try AlignmentTranscript.prepare(markdown: "A hobbit-hole.")
    #expect(transcript.speechWordToDisplayWord.count == 3)
    let display = transcript.displayText as NSString
    #expect(transcript.displayWordRanges.map { display.substring(with: $0) } == ["A", "hobbit", "hole"])
}
