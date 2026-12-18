import BookImport
import Foundation
import SwiftUI

struct MarkdownTextHelper {
    /// Strips inline Markdown characters and returns clean text for G2P/TTS and layout length matching.
    nonisolated static func cleanText(from markdown: String) -> String {
        guard !markdown.isEmpty else { return "" }
        if let attrString = try? AttributedString(
            markdown: markdown,
            options: AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        ) {
            return String(attrString.characters)
        }
        return markdown
    }

    /// Converts Markdown text into an NSAttributedString. See `attributedString(from projection:...)`.
    static func attributedString(
        from markdown: String,
        fontSize: Double,
        fontDesign: ReaderFontDesign,
        fontWeight: ReaderFontWeight = .regular,
        lineSpacing: Double,
        textOpacity: Double
    ) -> NSAttributedString {
        attributedString(
            from: MarkdownProjection.make(body: markdown), fontSize: fontSize, fontDesign: fontDesign,
            fontWeight: fontWeight, lineSpacing: lineSpacing, textOpacity: textOpacity)
    }

    /// Styles a projection with base font, design, line spacing and opacity, keeping its bold and italic marks.
    /// The string equals the projection's text exactly: styling never inserts or removes characters.
    static func attributedString(
        from projection: TextProjection,
        fontSize: Double,
        fontDesign: ReaderFontDesign,
        fontWeight: ReaderFontWeight = .regular,
        lineSpacing: Double,
        textOpacity: Double
    ) -> NSAttributedString {
        guard !projection.text.isEmpty else { return NSAttributedString() }

        let defaultFont = fontDesign.font(size: fontSize, weight: fontWeight)
        #if os(macOS)
            // Resolve opacity at draw time so cached text follows the reader's appearance.
            let baseColor = NSColor(name: nil) { appearance in
                let dark = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
                return (dark ? NSColor.white : NSColor.black).withAlphaComponent(textOpacity)
            }
        #else
            let baseColor = UIColor.label.withAlphaComponent(textOpacity)
        #endif

        let paragraphStyle = NSMutableParagraphStyle()
        paragraphStyle.lineHeightMultiple = CGFloat(lineSpacing)

        let result = NSMutableAttributedString(
            string: projection.text,
            attributes: [
                .font: defaultFont,
                .foregroundColor: baseColor,
                .paragraphStyle: paragraphStyle,
            ])
        let length = result.length
        for inline in projection.inlines where inline.kind == .text && !inline.marks.isEmpty {
            // An invalid range drops its formatting, never the text.
            guard inline.range.location >= 0, inline.range.length > 0, inline.range.upperBound <= length else {
                continue
            }
            let bold = inline.marks.contains(.strong)
            let italic = inline.marks.contains(.emphasis)
            var attributes: [NSAttributedString.Key: Any] = [
                .font: fontDesign.font(size: fontSize, weight: fontWeight, bold: bold, italic: italic)
            ]
            if italic && fontDesign == .rounded { attributes[.obliqueness] = 0.2 }
            result.addAttributes(attributes, range: inline.range.nsRange)
        }
        return result
    }
}
