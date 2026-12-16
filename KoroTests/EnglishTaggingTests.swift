import MisakiKit
import Testing
@testable import Koro

struct EnglishTaggingTests {
    @Test func kokoroKeepsTimeAbbreviationsTogetherBeforeAComma() throws {
        let text = """
        Our flight to Chicago leaves at 6 a.m., which means we will have to set the alarm for half past three, \
        skip breakfast at home, and leave the house no later than four if we want to get through security in time.
        """
        let pieces = TTSService.splitIntoParagraphs(TTSService.normalizeText(text))
        #expect(pieces == [text])
        let g2p = try TTSService.kokoroPhonemizer(british: false, fallback: nil)
        let tokens = pieces.flatMap { g2p.phonemize(text: $0).1 }
        #expect(tokens.contains { $0.text == "a.m." && $0.phonemes?.isEmpty == false })
    }

    @Test func kokoroRepairsMissingSpacesWithoutSplittingInitialsOrDecimals() {
        #expect(TTSService.normalizeText("We left.J.R.R. Tolkien arrived.") == "We left. J.R.R. Tolkien arrived.")
        #expect(TTSService.normalizeText("We arrived.10 minutes later") == "We arrived. 10 minutes later")
        #expect(TTSService.normalizeText("5 p.m. in the U.S.A. costs 3.14.Wait!Really?Yes.") ==
            "5 p.m. in the U.S.A. costs 3.14. Wait! Really? Yes.")
    }

    @Test(arguments: [false, true])
    func kokoroDistinguishesArticlesFromLetterNames(british: Bool) throws {
        let g2p = try TTSService.kokoroPhonemizer(british: british, fallback: nil)
        let text = """
        Yet if you should forget me for a while
        A vestige of the thoughts that once I had,
        It was snowing again. Gentle six-pointed flakes from a picture book, settling on her jacket sleeve.
        Plan A.
        """
        let phones = TTSService.splitIntoParagraphs(text).flatMap { paragraph in
            g2p.phonemize(text: paragraph).1
                .filter { $0.text.lowercased() == "a" }
                .map { $0.phonemes ?? "" }
        }
        #expect(phones == ["ɐ", "ɐ", "ɐ", "ˈA"])
    }
}
