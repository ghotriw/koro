import BookImport
import Foundation
import KoroLibrary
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
        textOpacity: Double,
        blocks: [ReaderBlockStyle] = []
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
        let blocks = blocks.filter { $0.range.location >= 0 && $0.range.length > 0 && NSMaxRange($0.range) <= length }
            .sorted { $0.range.location < $1.range.location }
        let looks = blocks.map {
            BlockLook(
                $0, fontSize: fontSize, fontDesign: fontDesign, fontWeight: fontWeight, lineSpacing: lineSpacing)
        }
        for (block, look) in zip(blocks, looks) {
            var attributes: [NSAttributedString.Key: Any] = [
                .font: fontDesign.font(
                    size: look.size, weight: fontWeight, bold: look.bold, italic: look.italic),
                .paragraphStyle: look.paragraphStyle(of: block, in: projection.text as NSString),
            ]
            if look.italic && fontDesign == .rounded { attributes[.obliqueness] = 0.2 }
            result.addAttributes(attributes, range: block.range)
            // Lines after a hard break are paragraphs of their own to the text system: they keep the block's
            // indent but none of its spacing.
            for (range, style) in look.continuationStyles(of: block, in: projection.text as NSString) {
                result.addAttribute(.paragraphStyle, value: style, range: range)
            }
        }
        for inline in projection.inlines where inline.kind == .text && !inline.marks.isEmpty {
            // An invalid range drops its formatting, never the text.
            guard inline.range.location >= 0, inline.range.length > 0, inline.range.upperBound <= length else {
                continue
            }
            // The block the run lies in decides its size and base traits.
            let look = BlockLook.containing(inline.range.location, blocks: blocks, looks: looks)
            let bold = inline.marks.contains(.strong) || look?.bold == true
            let italic = inline.marks.contains(.emphasis) || look?.italic == true
            var attributes: [NSAttributedString.Key: Any] = [
                .font: fontDesign.font(
                    size: look?.size ?? CGFloat(fontSize), weight: fontWeight, bold: bold, italic: italic)
            ]
            if italic && fontDesign == .rounded { attributes[.obliqueness] = 0.2 }
            result.addAttributes(attributes, range: inline.range.nsRange)
        }
        return result
    }
}

/// The look of one block: size and traits of its font, and its paragraph layout. Sizes and indents scale with the
/// reader's font size; a label's width is measured in the reader's font.
private struct BlockLook {
    var size: CGFloat
    var bold = false
    var italic = false
    var spaceBefore: CGFloat = 0
    var spaceAfter: CGFloat = 0
    var firstLineIndent: CGFloat = 0
    var indent: CGFloat = 0
    var lineSpacing: Double

    private static let headingScale: [CGFloat] = [1.6, 1.4, 1.2, 1.1, 1.0, 1.0]
    /// One level of a quote or an unordered list, in ems.
    private static let step: CGFloat = 1.5
    /// Space after a block, in ems.
    private static let paragraphGap: CGFloat = 0.6
    private static let listGap: CGFloat = 0.3

    init(
        _ block: ReaderBlockStyle, fontSize: Double, fontDesign: ReaderFontDesign, fontWeight: ReaderFontWeight,
        lineSpacing: Double
    ) {
        let em = CGFloat(fontSize)
        size = em
        self.lineSpacing = lineSpacing
        if case .heading(let level) = block.role {
            size = em * Self.headingScale[min(max(level, 1), 6) - 1]
            bold = true
            spaceBefore = em * 0.9
            spaceAfter = em * 0.4
        }
        italic = block.isQuoted
        // The projection separates blocks with a single line break: the gap after each block is what shows
        // paragraphs apart. Items of a list sit closer together.
        let inList = block.indents.contains { if case .quote = $0 { false } else { true } }
        spaceAfter = max(spaceAfter, em * (inList ? Self.listGap : Self.paragraphGap))
        if block.spaceBefore { spaceBefore = max(spaceBefore, em * 0.5) }
        if block.spaceAfter { spaceAfter = max(spaceAfter, em * 0.5) }

        // Walk the containers from the outside: each quote and bullet moves the text in; a label hangs, so the
        // text after it lines up and the first line starts where the item starts.
        let font = fontDesign.font(size: em, weight: fontWeight)
        var indent: CGFloat = 0
        var pendingStart: CGFloat?
        for container in block.indents {
            switch container {
            case .quote:
                indent += em * Self.step
            case .bullet:
                indent += em * Self.step
                pendingStart = nil
            case .number(let label, let startsHere):
                let start = pendingStart ?? indent
                indent += (label as NSString).size(withAttributes: [.font: font]).width.rounded(.up)
                pendingStart = startsHere ? start : nil
            }
        }
        firstLineIndent = pendingStart ?? indent
        self.indent = indent
    }

    func paragraphStyle(of block: ReaderBlockStyle, in text: NSString) -> NSParagraphStyle {
        let style = NSMutableParagraphStyle()
        style.lineHeightMultiple = CGFloat(lineSpacing)
        style.firstLineHeadIndent = firstLineIndent
        style.headIndent = indent
        // A block that ends in a hard break is several paragraphs to the text system; spacing goes to the ends.
        style.paragraphSpacingBefore = spaceBefore
        style.paragraphSpacing = hasBreaks(block, in: text) ? 0 : spaceAfter
        return style
    }

    private func breakOffsets(of block: ReaderBlockStyle, in text: NSString) -> [Int] {
        var result: [Int] = []
        var index = block.range.location
        let end = NSMaxRange(block.range)
        while index < end {
            let found = text.range(of: "\n", options: [], range: NSRange(location: index, length: end - index))
            guard found.location != NSNotFound else { break }
            result.append(found.location)
            index = NSMaxRange(found)
        }
        return result
    }

    private func hasBreaks(_ block: ReaderBlockStyle, in text: NSString) -> Bool {
        text.range(of: "\n", options: [], range: block.range).location != NSNotFound
    }

    /// Styles of the lines after the block's hard breaks: the first line keeps spacing before, the last spacing
    /// after, and a line after a break starts at the block's head indent.
    func continuationStyles(of block: ReaderBlockStyle, in text: NSString) -> [(NSRange, NSParagraphStyle)] {
        let breaks = breakOffsets(of: block, in: text)
        guard !breaks.isEmpty else { return [] }
        var result: [(NSRange, NSParagraphStyle)] = []
        let end = NSMaxRange(block.range)
        for (index, offset) in breaks.enumerated() {
            let start = offset + 1
            guard start < end else { continue }
            let last = index == breaks.count - 1
            let style = NSMutableParagraphStyle()
            style.lineHeightMultiple = CGFloat(lineSpacing)
            style.firstLineHeadIndent = indent
            style.headIndent = indent
            style.paragraphSpacing = last ? spaceAfter : 0
            result.append((NSRange(location: start, length: end - start), style))
        }
        return result
    }

    static func containing(_ offset: Int, blocks: [ReaderBlockStyle], looks: [BlockLook]) -> BlockLook? {
        var low = 0
        var high = blocks.count
        while low < high {
            let mid = (low + high) / 2
            if blocks[mid].range.location <= offset { low = mid + 1 } else { high = mid }
        }
        guard low > 0, offset < NSMaxRange(blocks[low - 1].range) else { return nil }
        return looks[low - 1]
    }
}
