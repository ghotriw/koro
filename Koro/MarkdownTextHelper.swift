import Foundation
import SwiftUI

#if os(macOS)
    import AppKit
    private typealias ReaderFont = NSFont
#else
    import UIKit
    private typealias ReaderFont = UIFont
#endif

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
        lineSpacing: Double,
        textOpacity: Double
    ) -> NSAttributedString {
        guard !markdown.isEmpty else { return NSAttributedString() }

        let baseFont = ReaderFont.systemFont(ofSize: CGFloat(fontSize))
        let designDescriptor = baseFont.fontDescriptor.withDesign(fontDesign.uiFontDesign) ?? baseFont.fontDescriptor
        #if os(macOS)
            // Resolve opacity at draw time so cached text follows the reader's appearance.
            let baseColor = NSColor(name: nil) { appearance in
                let dark = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
                return (dark ? NSColor.white : NSColor.black).withAlphaComponent(textOpacity)
            }
            let defaultFont = NSFont(descriptor: designDescriptor, size: fontSize) ?? baseFont
        #else
            let baseColor = UIColor.label.withAlphaComponent(textOpacity)
            let defaultFont = UIFont(descriptor: designDescriptor, size: fontSize)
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
            #if os(macOS)
                var runFont = defaultFont
                if bold { runFont = NSFontManager.shared.convert(runFont, toHaveTrait: .boldFontMask) }
                if italic { runFont = NSFontManager.shared.convert(runFont, toHaveTrait: .italicFontMask) }
            #else
                var traits = UIFontDescriptor.SymbolicTraits()
                if bold { traits.insert(.traitBold) }
                if italic { traits.insert(.traitItalic) }
                let descriptor =
                    traits.isEmpty ? designDescriptor : designDescriptor.withSymbolicTraits(traits) ?? designDescriptor
                let runFont = UIFont(descriptor: descriptor, size: fontSize)
            #endif
            let runAttributes: [NSAttributedString.Key: Any] = [
                .font: runFont,
                .foregroundColor: baseColor,
                .paragraphStyle: paragraphStyle,
            ]

            result.append(NSAttributedString(string: runText, attributes: runAttributes))
        }

        return result
    }
}
