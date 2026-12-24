import MisakiKit
import Testing

@testable import Koro
@testable import KoroLibrary

struct EnglishTaggingTests {
    @Test(arguments: [false, true])
    func kokoroSpeaksClockTimesAsOneWordSpan(british: Bool) throws {
        let g2p = try KokoroText.phonemizer(british: british, fallback: nil)
        let line = "Every Tuesday at precisely 3:47 a.m.,"
        let tokens = KokoroText.tokens(KokoroText.normalize(line), g2p: g2p)
        #expect(tokens.map { $0.text + $0.whitespace }.joined() == line)
        #expect(tokens.suffix(3).map(\.text) == ["3:47", "a.m.", ","])
        let attached = KokoroText.tokens(KokoroText.normalize("3:47a.m.,"), g2p: g2p)
        #expect(attached.map(\.text) == ["3:47", "a.m.", ","])
        #expect(attached.map(\.phonemes) == tokens.suffix(3).map(\.phonemes))
        for line in ["3.47p.m.,", "3.47 p.m.,", "3.47P.M.,"] {
            let dotted = KokoroText.tokens(KokoroText.normalize(line), g2p: g2p)
            #expect(dotted.first?.text == "3.47")
            let reference = KokoroText.tokens("3:47 p.m.,", g2p: g2p)
            #expect(dotted.map(\.phonemes) == reference.map(\.phonemes))
        }
        for line in ["The dilution ratio is 1:10.", "A ratio of 1:10", "Ratio: 1:10"] {
            let ratio = KokoroText.tokens(line, g2p: g2p)
            #expect(!ratio.contains { $0.text == "1:10" })
            #expect(ratio.map(\.phonemes) == g2p.phonemize(text: line).1.map(\.phonemes))
        }
        #expect(KokoroText.tokens("Meet at 1:10", g2p: g2p).last?.text == "1:10")
        for (text, reading) in [
            ("3:47", "three forty seven"), ("03:45PM", "three forty five PM"),
            ("03.00pm", "three PM"),
            ("03:00", "three"), ("1:06", "one oh six"), ("10:30", "ten thirty"),
        ] {
            let words = KokoroText.tokens(text, g2p: g2p)
            #expect(words.map(\.text) == [text])
            #expect(words.first?.phonemes == g2p.phonemize(text: reading).0)
        }
        // Bare AM after a spelled-out number can be tagged as the verb "am".
        let morning = KokoroText.tokens("03.45am", g2p: g2p)
        let am = try #require(tokens.first { $0.text == "a.m." }?.phonemes)
        let expected = g2p.phonemize(text: "three forty five").0 + " " + am
        #expect(morning.first?.phonemes == expected)

        for text in ["3:1", "3:4", "123:06", "3:60", "24:01", "12:30:45", "12.30", "3 : 47"] {
            let words = KokoroText.tokens(text, g2p: g2p)
            #expect(words.map(\.phonemes) == g2p.phonemize(text: text).1.map(\.phonemes))
        }
    }

    @Test(arguments: [
        "Visit www.example.com or write to anna@example.org today.",
        "Mr. Jones visited the U.S. at 10 a.m. and left at 5 p.m. in 20°C.",
        "Compare e.g. apples vs. pears, i.e. fruit.",
        "Use .5, -.5, 1,234,567.89, -1,234.5°F and 1.2.3.",
        "The deadline is 12/05/2025 at 10:30 a.m.",
        "Dr. Smith and Prof. Jones live on Elm St.",
        "At 3:47 a.m, the socks vote.",
        "See www.kyutai.org. Pi is 3.14.",
        "The ratio was 3:1 and the score 2-0.",
        "Call 555-0199 before 9 pm.",
        "Hello.world",
    ])
    func kokoroPreservesInternalPunctuation(text: String) {
        #expect(KokoroText.normalize(text) == text)
        let paragraph = Array(repeating: text, count: 12).joined(separator: " ")
        let pieces = KokoroText.splitIntoParagraphs(paragraph, maxPiece: 75)
        #expect(pieces.joined(separator: " ") == paragraph)
    }

    @Test func kokoroKeepsTimeAbbreviationsTogetherBeforeAComma() throws {
        let text = """
            Our flight to Chicago leaves at 6 a.m., which means we will have to set the alarm for half past three, \
            skip breakfast at home, and leave the house no later than four if we want to get through security in time.
            """
        let pieces = KokoroText.splitIntoParagraphs(KokoroText.normalize(text))
        #expect(pieces == [text])
        let g2p = try KokoroText.phonemizer(british: false, fallback: nil)
        let tokens = pieces.flatMap { g2p.phonemize(text: $0).1 }
        #expect(tokens.contains { $0.text == "a.m." && $0.phonemes?.isEmpty == false })
    }

    @Test func kokoroSpeaksHyphenatedNamesWithoutAPause() throws {
        let g2p = try KokoroText.phonemizer(british: false, fallback: nil)
        let line = "the orbital laundromat of Neptune-7 to vote, grey-pink, pages 10-20"
        let tokens = KokoroText.tokens(KokoroText.normalize(line), g2p: g2p)
        #expect(tokens.map { $0.text + $0.whitespace }.joined() == line)
        let dashes = tokens.filter { $0.text == "-" }.map(\.phonemes)
        #expect(dashes.prefix(2) == [" ", " "])
    }

    @Test func kokoroRepairsMissingSpacesWithoutSplittingInitialsOrDecimals() {
        #expect(KokoroText.normalize("We left.J.R.R. Tolkien arrived.") == "We left. J.R.R. Tolkien arrived.")
        #expect(KokoroText.normalize("We arrived.10 minutes later") == "We arrived. 10 minutes later")
        #expect(
            KokoroText.normalize("5 p.m. in the U.S.A. costs 3.14.Wait!Really?Yes.")
                == "5 p.m. in the U.S.A. costs 3.14. Wait! Really? Yes.")
    }

    @Test(arguments: [false, true])
    func kokoroDistinguishesArticlesFromLetterNames(british: Bool) throws {
        let g2p = try KokoroText.phonemizer(british: british, fallback: nil)
        let text = """
            Yet if you should forget me for a while
            A vestige of the thoughts that once I had,
            It was snowing again. Gentle six-pointed flakes from a picture book, settling on her jacket sleeve.
            Plan A.
            """
        let phones = KokoroText.splitIntoParagraphs(text).flatMap { paragraph in
            g2p.phonemize(text: paragraph).1
                .filter { $0.text.lowercased() == "a" }
                .map { $0.phonemes ?? "" }
        }
        #expect(phones == ["ɐ", "ɐ", "ɐ", "ˈA"])
    }
}
