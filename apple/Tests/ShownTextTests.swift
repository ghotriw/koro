import Foundation
import SwiftUI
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
    #expect(ReaderStyle(rawValue: "New York|19.0|1.25") == ReaderStyle(size: 19, lineSpacing: 1.25))
}

@Test func readerSpacing() {
    let style = ReaderStyle(size: 20, lineSpacing: 0.8, characterSpacing: -5, wordSpacing: 20, margins: -10)
    #expect(ReaderStyle(rawValue: style.rawValue) == style)
    #expect(ReaderStyle(rawValue: "New York|19.0|1.25|Regular") == ReaderStyle(size: 19, lineSpacing: 1.25))
    #expect(style.margin(width: 400) == 0)
    #expect(ReaderStyle(margins: 10).margin(width: 400) == 60)
    let source = ReadingText(text: "a 📖", blocks: [], spans: [], chapters: [])
    let shown = ShownText(source, images: [:], style: style)
    #expect(shown.attributed.string == source.text)
    #expect(shown.attributed.attribute(.kern, at: 0, effectiveRange: nil) as? Double == -1)
    #expect(shown.attributed.attribute(.kern, at: 1, effectiveRange: nil) as? Double == 3)
}

@Test func lineHeightUsesPointSize() throws {
    let style = ReaderStyle(size: 22, lineSpacing: 1.4)
    for kind: ReadingBlockKind? in [nil, .paragraph] {
        let blocks = kind.map {
            [ReadingBlock(start: 0, end: 4, kind: $0, quotes: 0, lists: 0, marker: .none)]
        } ?? []
        let source = ReadingText(text: "Text", blocks: blocks, spans: [], chapters: [])
        let text = ShownText(source, images: [:], style: style).attributed
        let paragraph = try #require(text.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle)
        let font = try #require(text.attribute(.font, at: 0, effectiveRange: nil) as? PlatformFont)
        #expect(paragraph.minimumLineHeight == font.pointSize * 1.4)
        #expect(paragraph.maximumLineHeight == paragraph.minimumLineHeight)
    }
}

@Test func largerHeadingsUseTighterLineSpacing() throws {
    let heights = [42.7625, 39.4429, 36.4833, 35.2, 34.1, 34.1]
    for (index, height) in heights.enumerated() {
        let block = ReadingBlock(
            start: 0, end: 4, kind: .heading(level: UInt8(index + 1)), quotes: 0, lists: 0, marker: .none)
        let source = ReadingText(text: "Text", blocks: [block], spans: [], chapters: [])
        for spacing in [1.55, 0.8] {
            let style = ReaderStyle(size: 22, lineSpacing: spacing)
            let text = ShownText(source, images: [:], style: style).attributed
            let paragraph = try #require(text.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle)
            let font = try #require(text.attribute(.font, at: 0, effectiveRange: nil) as? PlatformFont)
            let expected = spacing == 0.8 ? font.pointSize * 1.1 : height
            #expect(abs(paragraph.minimumLineHeight - expected) < 0.001)
            #expect(paragraph.maximumLineHeight == paragraph.minimumLineHeight)
        }
    }
}

@Test func numberedListSpacing() throws {
    for marker in ["1. ", "123. "] {
        let text = marker + "Item"
        let block = ReadingBlock(
            start: 0, end: UInt32(text.utf16.count), kind: .paragraph, quotes: 0, lists: 1,
            marker: .number(length: UInt32(marker.utf16.count)))
        let source = ReadingText(text: text, blocks: [block], spans: [], chapters: [])
        let style = ReaderStyle(size: 20, characterSpacing: 5, wordSpacing: 10)
        let shown = ShownText(source, images: [:], style: style).attributed
        let paragraph = try #require(shown.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle)
        let label = NSMutableAttributedString(
            attributedString: shown.attributedSubstring(from: NSRange(location: 0, length: marker.utf16.count)))
        label.removeAttribute(.paragraphStyle, range: NSRange(location: 0, length: label.length))
        #expect(abs(paragraph.firstLineHeadIndent + label.size().width - paragraph.headIndent) < 0.01)
    }
}

#if os(macOS)
    struct BookImageTests {
        @MainActor @Test func bookImageDrawsInTheMacReader() throws {
            let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".tiff")
            let picture = NSImage(size: NSSize(width: 80, height: 60), flipped: false) { rect in
                NSColor.red.setFill()
                rect.fill()
                return true
            }
            try #require(picture.tiffRepresentation).write(to: file)
            defer { try? FileManager.default.removeItem(at: file) }
            let shown = ShownText(sample(), images: ["x": file.path], style: ReaderStyle())
            let view = NSTextView(usingTextLayoutManager: true)
            view.frame = CGRect(x: 0, y: 0, width: 300, height: 400)
            view.textStorage?.setAttributedString(shown.attributed)
            view.layoutSubtreeIfNeeded()
            let bitmap = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: bitmap)
            let pixel = try #require(bitmap.colorAt(x: bitmap.pixelsWide / 2, y: Int(30 * CGFloat(bitmap.pixelsHigh) / view.bounds.height)))
            #expect(pixel.redComponent > 0.9 && pixel.greenComponent < 0.1)
        }
    }
#endif

@Test func readerPalettesSurviveTypographyReset() {
    var style = ReaderStyle(size: 30)
    style.light.warmth = -80
    style.dark.brightness = 0
    style.dark.contrast = 100
    #expect(ReaderStyle(rawValue: style.rawValue) == style)
    let saved = style
    style.typography = ReaderStyle()
    #expect(style.size == ReaderStyle().size)
    #expect(style.light == saved.light)
    #expect(style.dark == saved.dark)
    #expect(ReaderStyle(rawValue: "New York|22.0|1.55|Regular|0|0|0") == ReaderStyle())
}

@Test func readerColorsAtTheEndsOfTheSliders() {
    var colors = ReaderColors(contrast: 100, brightness: 0, warmth: 100)
    let night = colors.palette(dark: true)
    #expect(night.page == .zero)
    #expect(night.ink == SIMD3<Double>(repeating: 255))
    colors.brightness = 100
    colors.warmth = 0
    let day = colors.palette(dark: false)
    #expect(day.page == SIMD3<Double>(repeating: 255))
    #expect(day.ink == .zero)
    colors.contrast = 0
    colors.warmth = 100
    let paper = colors.palette(dark: false)
    #expect(paper.page.x > paper.page.z)
    #expect(paper.ink.x > paper.ink.z)
    #expect(paper.ink.x < paper.page.x)
}
