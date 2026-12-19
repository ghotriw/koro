import BookImport
import Foundation

#if os(macOS)
    import AppKit
#else
    import UIKit
#endif

/// An image of a chapter as the reader shows it: a line of text at the place of its block. Display only. The line
/// is not in the projection, so tapping, selection, notes, highlighting and the reading place keep counting in the
/// projection's text.
nonisolated struct ImagePlacement: Equatable, Sendable {
    /// The projection offset of the image block.
    var offset: Int
    /// The alternative text, or the neutral mark.
    var label: String

    static let neutralLabel = "Image"

    init(offset: Int, alt: String?) {
        self.offset = offset
        let trimmed = alt?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        label = trimmed.isEmpty ? Self.neutralLabel : trimmed
    }
}

nonisolated extension Entry {
    /// The image blocks of the chapter in reading order, with their alternative text. Empty for other entries and for
    /// a chapter that cannot be read.
    var imagePlacements: [ImagePlacement] {
        guard contentKind == .document, let document = try? chapterDocument() else { return [] }
        return document.imagePlacements(in: projection)
    }
}

nonisolated extension ChapterDocument {
    /// The image blocks of `projection`, the document's main-flow projection, in reading order.
    func imagePlacements(in projection: TextProjection) -> [ImagePlacement] {
        projection.blocks.filter { $0.kind == .image }.map { block in
            ImagePlacement(offset: block.range.location, alt: image(at: block.path)?.alt)
        }
    }

    /// The image block at a main-flow block path of the projection.
    func image(at path: NodePath) -> BookImport.Image? {
        func find(_ blocks: [Block], _ path: ArraySlice<Int>) -> BookImport.Image? {
            guard let first = path.first, blocks.indices.contains(first) else { return nil }
            let rest = path.dropFirst()
            switch blocks[first].content {
            case .image(let image): return rest.isEmpty ? image : nil
            case .quotation(let children): return find(children, rest)
            case .list(let list):
                guard let item = rest.first, list.items.indices.contains(item) else { return nil }
                return find(list.items[item].blocks, rest.dropFirst())
            default: return nil
            }
        }
        return find(blocks, path[...])
    }
}

/// How the displayed text differs from the projection's: image lines inserted at offsets. Converts ranges both ways.
///
/// A line is inserted where the projection has its block: after the text before it and before the line break that
/// follows. At the very start the line comes first, followed by a break.
nonisolated struct DisplayMap: Equatable {
    struct Insertion: Equatable {
        /// The projection offset it is inserted at.
        var at: Int
        var text: String
        var length: Int { text.utf16.count }
    }

    private(set) var insertions: [Insertion] = []

    init(_ placements: [ImagePlacement] = [], textLength: Int) {
        for placement in placements {
            let at = max(0, min(placement.offset, textLength))
            let text: String
            if textLength == 0 {
                text = (insertions.isEmpty ? "" : "\n") + placement.label
            } else if at == 0 {
                text = placement.label + "\n"
            } else {
                text = "\n" + placement.label
            }
            insertions.append(Insertion(at: at, text: text))
        }
    }

    /// A map of ready insertions, for text made of several chapters' texts: each chapter's own map, shifted.
    init(insertions: [Insertion]) {
        self.insertions = insertions
    }

    var isIdentity: Bool { insertions.isEmpty }

    /// A projection offset in the displayed text. A range's start lies after the lines inserted at its offset (the
    /// text there follows the line); its end lies before them.
    func displayOffset(_ offset: Int, isEnd: Bool = false) -> Int {
        var shift = 0
        for insertion in insertions where isEnd ? insertion.at < offset : insertion.at <= offset {
            shift += insertion.length
        }
        return offset + shift
    }

    func display(_ range: NSRange) -> NSRange {
        let start = displayOffset(range.location)
        let end = displayOffset(range.location + range.length, isEnd: true)
        return NSRange(location: start, length: max(0, end - start))
    }

    /// The projection offset of a displayed one; nil inside an inserted line.
    func projectionOffset(_ offset: Int) -> Int? {
        var shift = 0
        for insertion in insertions {
            let start = insertion.at + shift
            if offset < start { break }
            if offset < start + insertion.length { return nil }
            shift += insertion.length
        }
        return offset - shift
    }

    /// The displayed offset moved out of an inserted line to the projection offset it sits at.
    func clampedProjectionOffset(_ offset: Int) -> Int {
        var shift = 0
        for insertion in insertions {
            let start = insertion.at + shift
            if offset < start { break }
            if offset < start + insertion.length { return insertion.at }
            shift += insertion.length
        }
        return offset - shift
    }

    /// A displayed range as a projection range: an end that falls in an inserted line, or a start that does, moves to
    /// the line's place, so the range holds only projected text.
    func projection(_ range: NSRange) -> NSRange {
        let start = clampedProjectionOffset(range.location)
        let end = clampedProjectionOffset(range.location + range.length)
        return NSRange(location: start, length: max(0, end - start))
    }

    /// The projection's styled text with the image lines inserted, in a quieter italic.
    func decorate(_ text: NSAttributedString) -> NSAttributedString {
        guard !insertions.isEmpty else { return text }
        let result = NSMutableAttributedString(attributedString: text)
        for insertion in insertions.reversed() {
            let position = min(insertion.at, result.length)
            var attributes: [NSAttributedString.Key: Any] =
                result.length > 0
                ? result.attributes(at: min(position, result.length - 1), effectiveRange: nil) : [:]
            if let font = attributes[.font] as? ReaderFont {
                attributes[.font] = Self.italic(font)
            }
            #if os(macOS)
                attributes[.foregroundColor] = NSColor.secondaryLabelColor
            #else
                attributes[.foregroundColor] = UIColor.secondaryLabel
            #endif
            result.insert(NSAttributedString(string: insertion.text, attributes: attributes), at: position)
        }
        return result
    }

    private static func italic(_ font: ReaderFont) -> ReaderFont {
        #if os(macOS)
            return NSFontManager.shared.convert(font, toHaveTrait: .italicFontMask)
        #else
            let traits = font.fontDescriptor.symbolicTraits.union(.traitItalic)
            return font.fontDescriptor.withSymbolicTraits(traits).map { UIFont(descriptor: $0, size: font.pointSize) }
                ?? font
        #endif
    }
}
