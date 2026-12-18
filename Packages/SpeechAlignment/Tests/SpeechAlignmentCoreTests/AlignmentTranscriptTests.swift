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
    let transcript = try AlignmentTranscript.prepare(
        markdown: "Before.\n{unspoken}\nread silently\n{endunspoken}\nAfter.")
    #expect(transcript.displayText == "Before.\nread silently\nAfter.")
    #expect(!transcript.speechText.contains("read silently"))
    #expect(
        transcript.displayWordRanges.map { (transcript.displayText as NSString).substring(with: $0) } == [
            "Before", "After",
        ])
}

@Test func removingDirectivesPreservesAuthorBlankLinesAndWordOffsets() throws {
    let transcript = try AlignmentTranscript.prepare(
        markdown: "До.\n\n\n{static}\n**🔖 Примітка**\n{endstatic}\n\nПісля."
    )
    #expect(transcript.displayMarkdown == "До.\n\n\n**🔖 Примітка**\n\nПісля.")
    let display = transcript.displayText as NSString
    #expect(transcript.displayWordRanges.map { display.substring(with: $0) } == ["До", "Після"])
}

@Test func hyphenatedDisplayWordsKeepTheirOwnUTF16Ranges() throws {
    let transcript = try AlignmentTranscript.prepare(markdown: "A hobbit-hole.")
    #expect(transcript.speechWordToDisplayWord.count == 3)
    let display = transcript.displayText as NSString
    #expect(transcript.displayWordRanges.map { display.substring(with: $0) } == ["A", "hobbit", "hole"])
}

@Test func titleFollowsEditedHeader() throws {
    let body = "Chapter one\n{title: \"Inside body\"}"
    let prefix = "{skip: \"00:00:01\"}\r\n"
    var draft = prefix + "  {title: \"Original\"}\r\n" + body
    #expect(try AlignmentTranscript.headerTitle(in: draft) == "Original")
    draft = draft.replacingOccurrences(of: "Original", with: "Edited")
    #expect(try AlignmentTranscript.headerTitle(in: draft) == "Edited")
    #expect(try AlignmentTranscript.headerTitle(in: prefix + body) == nil)
    #expect(try AlignmentTranscript.headerTitle(in: "{title: \"Pasted\"}") == "Pasted")
}

@Test func renderedTextRangesAreUTF16CoordinatesOfTheTextItself() throws {
    let text = "Привіт, **світе** 😀 hobbit-hole!\n\nДруга."
    let transcript = try AlignmentTranscript.prepare(renderedText: text)
    #expect(transcript.displayText == text)
    #expect(transcript.displayMarkdown == text)
    let ns = text as NSString
    #expect(
        transcript.displayWordRanges.map { ns.substring(with: $0) } == [
            "Привіт", "світе", "hobbit", "hole", "Друга",
        ])
    #expect(transcript.speechWordToDisplayWord.count == 5)
}
