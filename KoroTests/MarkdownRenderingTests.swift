import BookImport
import Foundation
import Testing

@testable import Koro
@testable import KoroLibrary

#if os(macOS)
    import AppKit
#elseif os(iOS)
    import UIKit
#endif

/// What the reader draws holds exactly the text of the projection.
@Suite struct MarkdownRenderingTests {
    @Test(arguments: markdownFixtures)
    func projectionTextEqualsCleanText(markdown: String) {
        let projection = MarkdownProjection.make(body: markdown)
        #expect(projection.text.utf16.elementsEqual(MarkdownTextHelper.cleanText(from: markdown).utf16))
    }

    @Test(arguments: markdownFixtures)
    func theReadersAttributedStringEqualsTheProjection(markdown: String) {
        let projection = MarkdownProjection.make(body: markdown)
        let rendered = MarkdownTextHelper.attributedString(
            from: projection, fontSize: 18, fontDesign: .standard, lineSpacing: 1.5, textOpacity: 1)
        #expect(rendered.string.utf16.elementsEqual(projection.text.utf16))
        let fromMarkdown = MarkdownTextHelper.attributedString(
            from: markdown, fontSize: 18, fontDesign: .standard, lineSpacing: 1.5, textOpacity: 1)
        // The same styling through both entry points. Colors are dynamic and never compare equal.
        #expect(fromMarkdown.string == rendered.string)
        var index = 0
        while index < rendered.length {
            var range = NSRange(location: 0, length: 0)
            let font = rendered.attribute(.font, at: index, effectiveRange: &range)
            #expect(
                (fromMarkdown.attribute(.font, at: index, effectiveRange: nil) as AnyObject?)?.isEqual(font) == true)
            index = NSMaxRange(range)
        }
    }

    #if os(macOS)
        @Test @MainActor
        func theTranscriptStorageEqualsTheProjection() {
            for markdown in markdownFixtures {
                let projection = MarkdownProjection.make(body: markdown)
                let view = TranscriptTextView(
                    projection: projection, activeRange: nil, fontSize: 18, lineSpacing: 1.5, fontDesign: .standard,
                    textOpacity: 1, highlightColor: .yellow, onWordTapped: { _ in })
                let storage = NSTextStorage()
                view.render(in: storage, coordinator: TranscriptTextView.Renderer(view)) { _, _ in }
                #expect(storage.string.utf16.elementsEqual(projection.text.utf16))
            }
        }
    #endif

    #if os(macOS)
        @Test @MainActor
        func theReadingLineFindsTheNearestCharacterOnEmptyLines() throws {
            let view = TranscriptTextView.TranscriptView(usingTextLayoutManager: true)
            view.frame = CGRect(x: 0, y: 0, width: 400, height: 300)
            let text = "first\n\n\nlast"
            try #require(view.textStorage).setAttributedString(
                MarkdownTextHelper.attributedString(
                    from: text, fontSize: 18, fontDesign: .standard, lineSpacing: 1.5, textOpacity: 1))
            let manager = try #require(view.textLayoutManager)
            manager.ensureLayout(for: manager.documentRange)
            let origin = view.textContainerOrigin
            let length = (text as NSString).length
            var seen: [Int] = []
            for y in stride(from: 1.0, to: 120.0, by: 10.0) {
                let offset = try #require(view.nearestOffset(to: NSPoint(x: origin.x + 2, y: origin.y + y)))
                #expect(offset >= 0 && offset <= length)
                seen.append(offset)
            }
            // Moving down never moves back, and every line, empty ones too, answers.
            #expect(seen == seen.sorted())
            #expect(seen.first == 0)
            #expect(seen.contains { $0 > 5 })
        }
    #endif
}
