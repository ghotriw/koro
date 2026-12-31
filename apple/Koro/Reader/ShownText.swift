import KoroBindings
import SwiftUI

/// The text of a reader with its styles, made away from the main thread.
///
/// It is the text of the core with something put in at some places: an image, a bullet, the mark of a scene break. So an
/// offset on the screen is not one in the text; `source` and `shown` lead from one to the other. Everything outside this
/// type and the view counts in the text of the core.
nonisolated final class ShownText: @unchecked Sendable {
    let source: ReadingText
    let style: ReaderStyle
    /// Never changed after `init`.
    let attributed: NSAttributedString
    private let insertions: [Insertion]

    private struct Insertion {
        /// The offset in the text it comes before.
        var at: Int
        var length: Int
        /// What all insertions before this one add.
        var before: Int
    }

    init(_ source: ReadingText, images: [String: String], style: ReaderStyle) {
        self.source = source
        self.style = style
        var looks = Looks(style: style)
        let text = source.text as NSString
        let result = NSMutableAttributedString()
        var insertions: [Insertion] = []
        /// How much of the text is in the result.
        var done = 0

        func insert(_ piece: NSAttributedString, at offset: Int) {
            insertions.append(Insertion(at: offset, length: piece.length, before: result.length - done))
            result.append(piece)
        }
        func append(to end: Int, _ attributes: [NSAttributedString.Key: Any]) {
            guard end > done else { return }
            let piece = text.substring(with: NSRange(location: done, length: end - done))
            result.append(NSAttributedString(string: piece, attributes: attributes))
            done = end
        }

        result.beginEditing()
        var chapter = 0
        var attributes = looks.plain
        for (index, block) in source.blocks.enumerated() {
            while chapter + 1 < source.chapters.count, Int(source.chapters[chapter + 1].firstBlock) <= index { chapter += 1 }
            let (start, end) = (Int(block.start), Int(block.end))
            guard start < end else {
                // It has no text: at the start of its chapter it comes with a line break after it, elsewhere with one before.
                let isFirst = source.chapters.isEmpty || start == Int(source.chapters[chapter].start)
                let hasText = !source.chapters.isEmpty && source.chapters[chapter].end > source.chapters[chapter].start
                let isLeading = isFirst && (hasText || Int(source.chapters[chapter].firstBlock) == index)
                // The line break between the blocks before.
                if isLeading { append(to: start, attributes) }
                let piece = looks.object(block.kind, images: images)
                let lineBreak = NSAttributedString(string: "\n", attributes: isLeading ? looks.centered : attributes)
                let whole = NSMutableAttributedString(attributedString: isLeading ? piece : lineBreak)
                if !isLeading || hasText { whole.append(isLeading ? lineBreak : piece) }
                insert(whole, at: start)
                attributes = looks.centered
                continue
            }
            append(to: start, attributes)
            let next = index + 1 < source.blocks.count ? source.blocks[index + 1] : nil
            var number: String?
            if case .number(let length) = block.marker {
                number = text.substring(with: NSRange(location: start, length: min(Int(length), end - start)))
            }
            let look = looks.block(block, next: next, number: number)
            if case .bullet = block.marker { insert(NSAttributedString(string: "•\t", attributes: look.first), at: start) }
            // A line after a hard break is a paragraph to the text system: only the last one has the space after it.
            let last = text.range(of: "\n", options: .backwards, range: NSRange(location: start, length: end - start))
            if last.location != NSNotFound {
                let firstBreak = text.range(of: "\n", range: NSRange(location: start, length: end - start))
                append(to: NSMaxRange(firstBreak), look.broken)
                append(to: NSMaxRange(last), look.between)
                append(to: end, look.last)
                attributes = look.last
            } else {
                append(to: end, look.first)
                attributes = look.first
            }
        }
        append(to: text.length, attributes)
        self.insertions = insertions
        Self.style(result, spans: source.spans, blocks: source.blocks, looks: &looks) { Self.shown($0, in: insertions) }
        style.applySpacing(to: result)
        result.endEditing()
        attributed = result
    }

    private static func style(
        _ result: NSMutableAttributedString, spans: [ReadingSpan], blocks: [ReadingBlock], looks: inout Looks,
        shown: (Int) -> Int
    ) {
        var index = 0
        for span in spans {
            while index + 1 < blocks.count, blocks[index].end <= span.start { index += 1 }
            let start = shown(Int(span.start))
            let range = NSRange(location: start, length: Int(span.end - span.start))
            guard NSMaxRange(range) <= result.length, !blocks.isEmpty else { continue }
            result.addAttributes(looks.span(span.kind, in: blocks[index]), range: range)
            switch span.kind {
            case .link, .noteReference: result.addAttribute(.link, value: link(at: Int(span.start)), range: range)
            default: break
            }
        }
    }

    // MARK: - Links

    /// To the system a link is an address: then VoiceOver and the keyboard find it. Ours says where in the text the link is, and
    /// the core knows where it leads. So those of two notes side by side are not one link either.
    private static func link(at offset: Int) -> URL { URL(string: "koro-link:\(offset)")! }

    /// The offset of a link of the system.
    static func offset(of link: Any) -> Int? {
        guard let url = link as? URL, url.scheme == "koro-link" else { return nil }
        return Int(url.absoluteString.dropFirst("koro-link:".count))
    }

    /// A part of what is on the screen for another app, to which our addresses say nothing.
    static func copied(_ range: NSRange, of storage: NSTextStorage) -> NSAttributedString {
        let text = NSMutableAttributedString(attributedString: storage.attributedSubstring(from: range))
        text.removeAttribute(.link, range: NSRange(location: 0, length: text.length))
        return text
    }

    // MARK: - Offsets

    /// Where the character at an offset of the text is on the screen: after what comes before it.
    func shown(_ offset: Int) -> Int { Self.shown(offset, in: insertions) }

    /// Where to open a place: at the start of a chapter also what comes before its text, such as an image.
    func opening(_ offset: Int) -> Int {
        guard source.chapters.contains(where: { Int($0.start) == offset }) else { return shown(offset) }
        let index = Self.first(insertions) { $0.at >= offset }
        return offset + (index < insertions.count ? insertions[index].before : added)
    }

    func shown(_ range: NSRange) -> NSRange {
        guard range.length > 0 else { return NSRange(location: shown(range.location), length: 0) }
        let start = shown(range.location)
        return NSRange(location: start, length: shown(NSMaxRange(range) - 1) + 1 - start)
    }

    /// The offset in the text of a place on the screen. What was put in stands for the place it is at.
    func source(_ offset: Int) -> Int {
        let index = Self.first(insertions) { $0.at + $0.before > offset }
        guard index > 0 else { return offset }
        let last = insertions[index - 1]
        return max(last.at, offset - last.before - last.length)
    }

    func source(_ range: NSRange) -> NSRange {
        let start = source(range.location)
        return NSRange(location: start, length: max(0, source(NSMaxRange(range)) - start))
    }

    private var added: Int { insertions.last.map { $0.before + $0.length } ?? 0 }

    private static func shown(_ offset: Int, in insertions: [Insertion]) -> Int {
        let index = first(insertions) { $0.at > offset }
        return index == 0 ? offset : offset + insertions[index - 1].before + insertions[index - 1].length
    }

    /// The first insertion that matches, when all after it do too.
    private static func first(_ insertions: [Insertion], _ matches: (Insertion) -> Bool) -> Int {
        var (low, high) = (0, insertions.count)
        while low < high {
            let middle = (low + high) / 2
            if matches(insertions[middle]) { high = middle } else { low = middle + 1 }
        }
        return low
    }

    // MARK: - Chapters

    /// The chapter an offset is in. The line break after a chapter belongs to it.
    func chapter(at offset: Int) -> ReadingChapter? {
        source.chapters.last { Int($0.start) <= offset }
    }

    /// Whether the chapter still has the text a place was made in.
    func has(_ made: TextIdentity, for entry: String) -> Bool {
        source.chapters.contains { $0.entry == entry && $0.text == made }
    }

    func offset(entry: String, _ place: UInt32) -> Int? {
        source.chapters.first { $0.entry == entry }.map { Int($0.start) + min(Int(place), Int($0.end - $0.start)) }
    }
}

// MARK: - Looks

/// The attributes of each kind of block, made once: a book has tens of thousands of blocks of few kinds.
private nonisolated struct Looks {
    typealias Attributes = [NSAttributedString.Key: Any]

    struct Block {
        /// Of a block in one piece.
        var first: Attributes
        /// Of one with hard breaks: its first line, those between, and the last.
        var broken: Attributes
        var between: Attributes
        var last: Attributes
    }

    private struct Key: Hashable {
        var level: UInt8
        var quotes: UInt8
        var lists: UInt8
        var isTight: Bool
        var isFirst: Bool
        var number: String?
        var isBullet: Bool
    }

    private struct FontKey: Hashable {
        var level: UInt8
        var bold: Bool
        var italic: Bool
        var small: Bool
    }

    let style: ReaderStyle
    let plain: Attributes
    let centered: Attributes
    private var blocks: [Key: Block] = [:]
    private var fonts: [FontKey: PlatformFont] = [:]
    private var em: CGFloat { style.size }

    private static let ink = KoroTheme.ink
    private static let link = KoroTheme.link
    #if os(macOS)
        private static let quiet = NSColor.secondaryLabelColor
    #else
        private static let quiet = UIColor.secondaryLabel
    #endif

    init(style: ReaderStyle) {
        self.style = style
        let font = style.family.font(size: style.size, weight: style.weight)
        let paragraph = Self.paragraph(height: style.lineHeight(for: font))
        plain = [.font: font, .foregroundColor: Self.ink, .paragraphStyle: paragraph.copy()]
        let middle = NSMutableParagraphStyle()
        middle.alignment = .center
        middle.paragraphSpacing = style.size * 0.8
        middle.paragraphSpacingBefore = style.size * 0.8
        centered = [.font: font, .foregroundColor: Self.quiet, .paragraphStyle: middle.copy()]
    }

    private static func paragraph(height: CGFloat) -> NSMutableParagraphStyle {
        let paragraph = NSMutableParagraphStyle()
        paragraph.minimumLineHeight = height
        paragraph.maximumLineHeight = height
        return paragraph
    }

    /// What stands for a block without text.
    func object(_ kind: ReadingBlockKind, images: [String: String]) -> NSAttributedString {
        switch kind {
        case .image(let resource, let description):
            if let path = images[resource], let image = ImageAttachment(file: URL(filePath: path)) {
                let text = NSMutableAttributedString(attachment: image)
                text.addAttributes(centered, range: NSRange(location: 0, length: text.length))
                return text
            }
            return NSAttributedString(string: description ?? "Image", attributes: centered)
        case .unreadable: return NSAttributedString(string: "This chapter cannot be opened", attributes: centered)
        default: return NSAttributedString(string: "* * *", attributes: centered)
        }
    }

    mutating func block(_ block: ReadingBlock, next: ReadingBlock?, number: String?) -> Block {
        let isBullet = if case .bullet = block.marker { true } else { false }
        // Items of a list are closer together.
        let isTight = block.lists > 0 && (next?.lists ?? 0) > 0
        let key = Key(
            level: level(of: block), quotes: block.quotes, lists: block.lists, isTight: isTight, isFirst: block.start == 0,
            number: number, isBullet: isBullet)
        if let known = blocks[key] { return known }

        let font = font(for: key, bold: key.level > 0, italic: block.quotes > 0)
        let indent = CGFloat(block.quotes + block.lists) * em * 1.5
        let paragraph = Self.paragraph(height: style.lineHeight(for: font, isHeading: key.level > 0))
        paragraph.headIndent = indent
        paragraph.firstLineHeadIndent = indent
        paragraph.paragraphSpacing = em * (isTight ? 0.3 : 0.6)
        if key.level > 0 {
            paragraph.paragraphSpacingBefore = key.isFirst ? 0 : em * 0.9
            paragraph.paragraphSpacing = em * 0.4
        }
        // The marker hangs, so that the text after it lines up.
        if let number {
            let marker = NSMutableAttributedString(string: number, attributes: [.font: font])
            style.applySpacing(to: marker)
            let width = marker.size().width
            paragraph.headIndent = max(indent, width)
            paragraph.firstLineHeadIndent = paragraph.headIndent - width
        } else if isBullet {
            paragraph.firstLineHeadIndent = indent - em
            paragraph.tabStops = [NSTextTab(textAlignment: .natural, location: indent)]
        }
        let continued = paragraph.mutableCopy() as! NSMutableParagraphStyle
        continued.firstLineHeadIndent = paragraph.headIndent
        continued.paragraphSpacingBefore = 0
        func attributes(_ paragraph: NSMutableParagraphStyle, spaced: Bool) -> Attributes {
            let copy = paragraph.mutableCopy() as! NSMutableParagraphStyle
            if !spaced { copy.paragraphSpacing = 0 }
            return [.font: font, .foregroundColor: Self.ink, .paragraphStyle: copy.copy()]
        }
        let made = Block(
            first: attributes(paragraph, spaced: true), broken: attributes(paragraph, spaced: false),
            between: attributes(continued, spaced: false), last: attributes(continued, spaced: true))
        blocks[key] = made
        return made
    }

    mutating func span(_ kind: SpanKind, in block: ReadingBlock) -> Attributes {
        let level = level(of: block)
        let key = Key(
            level: level, quotes: block.quotes, lists: 0, isTight: false, isFirst: false, number: nil, isBullet: false)
        let (bold, italic) = (level > 0, block.quotes > 0)
        switch kind {
        case .strong: return [.font: font(for: key, bold: true, italic: italic)]
        case .emphasis: return [.font: font(for: key, bold: bold, italic: true)]
        case .strongEmphasis: return [.font: font(for: key, bold: true, italic: true)]
        case .link: return [.foregroundColor: Self.link]
        case .noteReference:
            return [
                .font: font(for: key, bold: bold, italic: false, small: true), .foregroundColor: Self.link,
                .baselineOffset: em * 0.35,
            ]
        }
    }

    private func level(of block: ReadingBlock) -> UInt8 {
        if case .heading(let level) = block.kind { min(max(level, 1), 6) } else { 0 }
    }

    private mutating func font(for key: Key, bold: Bool, italic: Bool, small: Bool = false) -> PlatformFont {
        let fontKey = FontKey(level: key.level, bold: bold, italic: italic, small: small)
        if let known = fonts[fontKey] { return known }
        let scale = [1, 1.6, 1.4, 1.2, 1.1, 1, 1][Int(key.level)] * (small ? 0.7 : 1)
        let font = style.family.font(size: em * scale, weight: style.weight, bold: bold, italic: italic)
        fonts[fontKey] = font
        return font
    }
}

/// An image of a book. Its size is known at once, and it is read when it comes on the screen.
private nonisolated final class ImageAttachment: NSTextAttachment, @unchecked Sendable {
    private let file: URL
    /// In pixels.
    private let size: CGSize
    /// It can be used from any thread.
    private nonisolated(unsafe) static let decoded: NSCache<NSString, PlatformImage> = {
        let cache = NSCache<NSString, PlatformImage>()
        cache.totalCostLimit = 64 << 20
        return cache
    }()

    init?(file: URL) {
        guard let size = Images.size(of: file) else { return nil }
        self.file = file
        self.size = size
        super.init(data: nil, ofType: nil)
        allowsTextAttachmentView = false
        #if os(macOS)
            // AppKit only asks image(for:...) to draw if an image is present. Keep decoding lazy.
            self.image = NSImage(size: size)
        #endif
    }

    required init?(coder: NSCoder) { nil }

    override func attachmentBounds(
        for attributes: [NSAttributedString.Key: Any], location: any NSTextLocation, textContainer: NSTextContainer?,
        proposedLineFragment: CGRect, position: CGPoint
    ) -> CGRect {
        let width = max(1, proposedLineFragment.width - 2 * (textContainer?.lineFragmentPadding ?? 0))
        // A small one is not blown up, a high one fits on a screen.
        let scale = min(1, width / size.width, max(320, width * 1.5) / size.height)
        return CGRect(x: 0, y: 0, width: size.width * scale, height: size.height * scale)
    }

    override func image(
        for bounds: CGRect, attributes: [NSAttributedString.Key: Any], location: any NSTextLocation,
        textContainer: NSTextContainer?
    ) -> PlatformImage? {
        let side = (max(bounds.width, bounds.height) * 2).rounded()
        let key = "\(side) \(file.path)" as NSString
        if let known = Self.decoded.object(forKey: key) { return known }
        guard let image = Images.load(file, side: side) else { return nil }
        #if os(macOS)
            let made = NSImage(cgImage: image, size: bounds.size)
        #else
            let made = UIImage(cgImage: image)
        #endif
        Self.decoded.setObject(made, forKey: key, cost: image.width * image.height * 4)
        return made
    }
}
