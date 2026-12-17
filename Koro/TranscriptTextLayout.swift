#if os(macOS)
    import AppKit
#else
    import UIKit
#endif

@MainActor
extension NSTextLayoutManager {
    /// Offsets refer to UTF-16 in the rendered transcript.
    func textRange(for range: NSRange) -> NSTextRange? {
        guard range.location != NSNotFound, range.location >= 0, range.length >= 0,
            let content = textContentManager,
            let start = content.location(content.documentRange.location, offsetBy: range.location),
            let end = content.location(start, offsetBy: range.length)
        else { return nil }
        return NSTextRange(location: start, end: end)
    }

    func utf16Range(for range: NSTextRange) -> NSRange? {
        guard let content = textContentManager else { return nil }
        return NSRange(
            location: content.offset(from: content.documentRange.location, to: range.location),
            length: content.offset(from: range.location, to: range.endLocation))
    }

    /// Resolve estimated paragraph heights before scrolling, especially with custom line spacing.
    func ensureLayoutThrough(_ range: NSTextRange) {
        guard let start = textContentManager?.documentRange.location,
            let prefix = NSTextRange(location: start, end: range.endLocation)
        else { return }
        ensureLayout(for: prefix)
    }

    /// Returns the first visual segment in text container coordinates.
    func firstSegmentRect(for range: NSTextRange) -> CGRect? {
        var result: CGRect?
        enumerateTextSegments(in: range, type: .standard) { _, rect, _, _ in
            if !rect.isNull { result = rect }
            return false
        }
        return result
    }

    /// The point must be in text container coordinates.
    func wordRange(at point: CGPoint) -> NSRange? {
        guard let content = textContentManager as? NSTextContentStorage,
            let selection = textSelectionNavigation.textSelection(
                for: .word, enclosing: point, inContainerAt: content.documentRange.location),
            let word = selection.textRanges.first
        else { return nil }

        // Navigation can return a nearby word in empty space. A wrapped word can have several segments.
        var hit = false
        enumerateTextSegments(in: word, type: .standard) { _, rect, _, _ in
            hit = rect.contains(point)
            return !hit
        }
        guard hit, let range = utf16Range(for: word), let text = content.textStorage?.string,
            (text as NSString).rangeOfCharacter(from: .alphanumerics, range: range).location != NSNotFound
        else { return nil }
        return range
    }

    /// A distant jump can change both the estimated document height and the word's position.
    /// Each pass lays out the new viewport before measuring again. Never repeat prefix layout here.
    func settleReveal(of word: NSTextRange, adjust: @escaping @MainActor (CGRect) -> Bool) -> Task<Void, Never> {
        Task { @MainActor [weak self] in
            for _ in 0..<4 {
                await Task.yield()
                guard !Task.isCancelled, let self else { return }
                textViewportLayoutController.layoutViewport()
                guard !Task.isCancelled, let rect = firstSegmentRect(for: word), adjust(rect) else { return }
            }
        }
    }
}

@MainActor
extension NSTextLayoutManager {
    /// The baseline is relative to each segment. Its offset includes the extra line spacing.
    func highlightPath(for range: NSRange, origin: CGPoint) -> CGPath? {
        guard let storage = (textContentManager as? NSTextContentStorage)?.textStorage,
            range.fits(in: storage.length),
            let font = storage.attribute(.font, at: range.location, effectiveRange: nil) as? ReaderFont,
            let word = textRange(for: range)
        else { return nil }

        let path = CGMutablePath()
        let size = font.pointSize
        let above = font.capHeight + size * 0.13
        let below = max(-font.descender, size * 0.2) + size * 0.04
        let padding = size * 0.1
        let radius = size * 0.16
        enumerateTextSegments(in: word, type: .standard) { _, segment, baseline, _ in
            guard !segment.isEmpty else { return true }
            let rect = CGRect(
                x: origin.x + segment.minX - padding, y: origin.y + segment.minY + baseline - above,
                width: segment.width + 2 * padding, height: above + below)
            path.addRoundedRect(in: rect, cornerWidth: radius, cornerHeight: radius)
            return true
        }
        return path.isEmpty ? nil : path
    }
}
