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

    /// Converts Markdown text into an NSAttributedString with base font, design, line spacing, and opacity,
    /// while preserving bold and italic symbolic traits.
    static func attributedString(
        from markdown: String,
        fontSize: Double,
        fontDesign: ReaderFontDesign,
        fontWeight: ReaderFontWeight = .regular,
        lineSpacing: Double,
        textOpacity: Double
    ) -> NSAttributedString {
        guard !markdown.isEmpty else { return NSAttributedString() }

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

        guard
            let attrString = try? AttributedString(
                markdown: markdown,
                options: AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
            )
        else {
            return NSAttributedString(
                string: markdown,
                attributes: [
                    .font: defaultFont,
                    .foregroundColor: baseColor,
                    .paragraphStyle: paragraphStyle,
                ]
            )
        }

        let result = NSMutableAttributedString()

        for run in attrString.runs {
            let runText = String(attrString[run.range].characters)
            guard !runText.isEmpty else { continue }

            let intent = run.inlinePresentationIntent
            let bold = intent?.contains(.stronglyEmphasized) == true
            let italic = intent?.contains(.emphasized) == true
            let runFont =
                bold || italic
                ? fontDesign.font(size: fontSize, weight: fontWeight, bold: bold, italic: italic) : defaultFont
            var runAttributes: [NSAttributedString.Key: Any] = [
                .font: runFont,
                .foregroundColor: baseColor,
                .paragraphStyle: paragraphStyle,
            ]

            if italic && fontDesign == .rounded { runAttributes[.obliqueness] = 0.2 }
            result.append(NSAttributedString(string: runText, attributes: runAttributes))
        }

        return result
    }
}
