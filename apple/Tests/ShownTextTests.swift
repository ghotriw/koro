import Foundation
import KoroBindings
import Testing

@testable import Koro

/// A book with images, a list, a chapter without text and one that cannot be read.
private func sample() -> ReadingText {
    func block(_ start: UInt32, _ end: UInt32, _ kind: ReadingBlockKind = .paragraph, lists: UInt8 = 0, _ marker: Marker = .none)
        -> ReadingBlock
    {
        ReadingBlock(start: start, end: end, kind: kind, quotes: 0, lists: lists, marker: marker)
    }
    let image = ReadingBlockKind.image(resource: "x", description: "Map")
    let text = "One\nfirst 📖\nlast\n\n\nTwo"
    func chapter(_ id: String, _ start: UInt32, _ end: UInt32, _ firstBlock: UInt32) -> ReadingChapter {
        ReadingChapter(
            entry: id, title: id, start: start, end: end, firstBlock: firstBlock, text: TextIdentity(version: 1, hash: id))
    }
    return ReadingText(
        text: text,
        blocks: [
            block(0, 0, image), block(0, 3, .heading(level: 1)), block(4, 12, lists: 1, .bullet), block(12, 12, image),
            block(13, 17), block(18, 18, image), block(18, 18, image), block(19, 19, .unreadable), block(20, 23),
        ],
        spans: [ReadingSpan(start: 4, end: 9, kind: .strong)],
        chapters: [chapter("a", 0, 17, 0), chapter("b", 18, 18, 5), chapter("c", 19, 19, 7), chapter("d", 20, 23, 8)])
}

@Test func whatHasNoTextStandsOnLinesOfItsOwn() {
    let shown = ShownText(sample(), images: [:], style: ReaderStyle())
    #expect(
        shown.attributed.string
            == "Map\nOne\n•\tfirst 📖\nMap\nlast\nMap\nMap\nThis chapter cannot be opened\nTwo")
}

@Test func everyCharacterIsFoundOnTheScreenAndBack() {
    let source = sample()
    let shown = ShownText(source, images: [:], style: ReaderStyle())
    let (text, screen) = (source.text as NSString, shown.attributed.string as NSString)
    for offset in 0..<text.length where text.character(at: offset) != 10 {
        #expect(screen.character(at: shown.shown(offset)) == text.character(at: offset), "\(offset)")
        #expect(shown.source(shown.shown(offset)) == offset)
    }
    // Any place on the screen has one in the text, and they never go back.
    let places = (0...screen.length).map { shown.source($0) }
    #expect(places == places.sorted() && places.first == 0 && places.last == text.length)
}

@Test func aRangeHasOnlyItsOwnText() {
    let source = sample()
    let shown = ShownText(source, images: [:], style: ReaderStyle())
    let screen = shown.attributed.string as NSString
    #expect(screen.substring(with: shown.shown(NSRange(location: 0, length: 3))) == "One")
    #expect(screen.substring(with: shown.shown(NSRange(location: 4, length: 8))) == "first 📖")
    #expect(shown.source(shown.shown(NSRange(location: 4, length: 8))) == NSRange(location: 4, length: 8))
}

@Test func aChapterOpensWithTheImageBeforeItsText() {
    let shown = ShownText(sample(), images: [:], style: ReaderStyle())
    #expect(shown.opening(0) == 0)
    // Elsewhere a place is that of its character.
    #expect(shown.opening(13) == shown.shown(13))
    #expect(shown.opening(20) == shown.attributed.length - 3)
    #expect(shown.chapter(at: 14)?.entry == "a" && shown.chapter(at: 20)?.entry == "d")
    #expect(shown.offset(entry: "d", 99) == 23 && shown.offset(entry: "none", 0) == nil)
}

@Test func anEmptyTextIsEmpty() {
    let shown = ShownText(ReadingText(text: "", blocks: [], spans: [], chapters: []), images: [:], style: ReaderStyle())
    #expect(shown.attributed.length == 0 && shown.shown(0) == 0 && shown.source(0) == 0)
}

@Test func theStyleIsStoredWhole() {
    let style = ReaderStyle(family: .iowan, size: 21, lineSpacing: 1.35)
    #expect(ReaderStyle(rawValue: style.rawValue) == style)
    #expect(ReaderStyle(rawValue: "nonsense") == nil)
}

/// Not the name of the case, which Foundation would give.
@Test func theErrorsOfTheCoreSayWhatHappened() {
    #expect(LibraryError.OtherFormat.text == "The library was made by another version of Koro")
    #expect(LibraryError.Failed(reason: "no luck").text == "No luck")
}

@Test func namedReaderFontsUseAvailableWeights() {
    #expect(!ReaderFamily.seravek.weights.contains(.light))
    #expect(ReaderFamily.georgia.weights == [.regular])
    #expect(ReaderFamily.georgia.font(size: 20, weight: .light, bold: true).fontName == "Georgia-Bold")
    #expect(
        ReaderFamily.avenir.font(size: 20, weight: .light, bold: true, italic: true).fontName
            == "AvenirNext-DemiBoldItalic")
    #expect(ReaderFamily.avenir.font(size: 20, weight: .medium).fontName == "AvenirNext-Medium")
}

@Test func missingMarkdownFaceIsRecheckedAfterCoreTextMatching() async {
    // Exercise the real Core Text callback with a locally installed family.
    var checks = 0
    let available = await ReaderFamily.georgia.prepare { name in
        guard name == "Georgia-BoldItalic" else { return true }
        checks += 1
        return false
    }
    #expect(!available)
    #expect(checks == 2)
}

@Test func everyNamedReaderFontChecksAvailability() async {
    for design in ReaderFamily.allCases {
        var names = Set<String>()
        let available = await design.prepare { name in
            names.insert(name)
            return true
        }
        #expect(available)
        switch design {
        case .standard, .serif, .rounded, .monospaced: #expect(names.isEmpty)
        default: #expect(names.count >= 4)
        }
    }
}

@Test func readerWeightSurvivesReopening() {
    let style = ReaderStyle(family: .avenir, weight: .medium)
    #expect(ReaderStyle(rawValue: style.rawValue) == style)
    #expect(ReaderStyle(rawValue: "New York|19.0|1.25") == ReaderStyle())
}
