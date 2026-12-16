import MisakiKit
import Testing
@testable import Koro

struct EnglishTaggingTests {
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
