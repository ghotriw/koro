import SwiftUI
import os

/// Places in a text that TextKit lays out as it is needed. Offsets are those on the screen, points those of the container.
extension NSTextLayoutManager {
    func textRange(_ range: NSRange) -> NSTextRange? {
        guard let content = textContentManager, range.location >= 0, range.length >= 0,
            let start = content.location(content.documentRange.location, offsetBy: range.location),
            let end = content.location(start, offsetBy: range.length)
        else { return nil }
        return NSTextRange(location: start, end: end)
    }

    /// Scrolls to a place without laying out the text before it, which takes seconds in a long book. Until a place is laid
    /// out its height is a guess, and laying it out moves it: so it is measured again until `scroll`, which gets a height,
    /// finds the view where it should be and says that nothing moved.
    func approach(_ range: NSTextRange, _ scroll: (CGFloat) -> Bool) {
        let started = ContinuousClock.now
        let viewport = textViewportLayoutController
        let isFar = viewport.viewportRange?.intersects(range) != true
        defer {
            let time = ContinuousClock.now - started
            if isFar { logger.notice("found a far place in \(time, privacy: .public)") }
        }
        if isFar {
            // How high the whole text is, about; else the view can take what is laid out for all of it.
            ensureLayout(for: NSTextRange(location: documentRange.endLocation))
            // Only this finds a far place after the lines broke elsewhere. Without it TextKit takes the place to come right
            // after the text that is laid out, and gets one screen nearer each time.
            _ = scroll(viewport.relocateViewport(to: range.location))
            viewport.layoutViewport()
        }
        for _ in 0..<8 {
            guard let line = firstLine(of: range), scroll(line.minY) else { return }
            viewport.layoutViewport()
        }
    }

    var showsEnd: Bool {
        guard let end = textViewportLayoutController.viewportRange?.endLocation else { return false }
        return end.compare(documentRange.endLocation) != .orderedAscending
    }

    /// The characters between two heights.
    func offsets(from top: CGFloat, to bottom: CGFloat) -> Range<Int>? {
        guard let first = nearestOffset(to: CGPoint(x: 1, y: max(0, top))) else { return nil }
        return first..<max(first, nearestOffset(to: CGPoint(x: CGFloat.greatestFiniteMagnitude, y: bottom)) ?? first)
    }

    func firstLine(of range: NSTextRange) -> CGRect? {
        var line: CGRect?
        enumerateTextSegments(in: range, type: .standard) { _, rect, _, _ in
            if !rect.isNull { line = rect }
            return false
        }
        return line
    }

    /// The offset nearest to a point on the screen, also beside the text, between its lines and below it.
    func nearestOffset(to point: CGPoint) -> Int? {
        guard let content = textContentManager, let viewport = textViewportLayoutController.viewportRange else { return nil }
        // Not `textLayoutFragment(for:)`: it goes through all paragraphs from the start that were ever laid out, and after
        // some reading took half a second.
        var nearest: NSTextLayoutFragment?
        enumerateTextLayoutFragments(from: viewport.location) { fragment in
            guard nearest == nil || fragment.rangeInElement.location.compare(viewport.endLocation) == .orderedAscending
            else { return false }
            nearest = fragment
            return fragment.layoutFragmentFrame.maxY <= point.y
        }
        guard let fragment = nearest, let element = fragment.textElement?.elementRange else { return nil }
        if point.y >= fragment.layoutFragmentFrame.maxY {
            return content.offset(from: content.documentRange.location, to: element.endLocation)
        }
        let start = content.offset(from: content.documentRange.location, to: element.location)
        let frame = fragment.layoutFragmentFrame
        let inside = CGPoint(x: point.x - frame.minX, y: point.y - frame.minY)
        let lines = fragment.textLineFragments
        guard let line = lines.first(where: { $0.typographicBounds.maxY >= inside.y }) ?? lines.last else { return start }
        let bounds = line.typographicBounds
        return start + line.characterIndex(for: CGPoint(x: inside.x - bounds.minX, y: inside.y - bounds.minY))
    }

    /// The character under a point, or beside it within `tolerance`: the label of a note is small.
    func character(at point: CGPoint, tolerance: CGFloat = 8) -> Int? {
        guard let near = nearestOffset(to: point) else { return nil }
        let candidates = [near - 1, near].compactMap { offset -> (offset: Int, distance: CGFloat)? in
            guard offset >= 0, let range = textRange(NSRange(location: offset, length: 1)),
                let rect = firstLine(of: range), rect.insetBy(dx: -tolerance, dy: -tolerance).contains(point)
            else { return nil }
            return (offset, abs(point.x - rect.midX))
        }
        return candidates.min { $0.distance < $1.distance }?.offset
    }
}

/// The text of a reader in a view of the system. Offsets in and out are those of `ShownText.source`.
struct ReaderTextView {
    let text: ShownText
    /// Drawn underlined.
    let notes: [NSRange]
    /// Where to go. Another number goes there, also to the same offset; a new text opens there.
    let jump: Jump
    let scroll: ReaderScroll
    var onTap: (Int) -> Void
    /// The user scrolled and stopped, with this place at the reading line.
    var onRead: (Int) -> Void
    var onAddNote: (NSRange) -> Void
    /// Told in a test what is at the reading line and what is underlined.
    var onProbe: (String) -> Void

    /// The tests of the interface cannot ask the text itself: the system compares all of it again for each of its
    /// paragraphs, and with a book they would wait for minutes.
    static let isTested = UserDefaults.standard.bool(forKey: "hidesTextFromTests")

    struct Jump: Equatable {
        var number = 0
        var offset = 0
    }

    /// The reading line, as a share of the height. A place that is opened comes to it, so reading and opening do not drift.
    static let line: CGFloat = 1 / 3

    final class State {
        var parent: ReaderTextView
        /// Set until the first text is there.
        var isNew = true
        var correction: Task<Void, Never>?
        private var showing: Task<Void, Never>?
        /// The place at the reading line, in the text: the one that was opened, or read to since.
        private var place = 0

        /// What came to the reading line last while the text moves, on the screen.
        var passing: Int?

        /// It on the screen.
        var target: NSRange? {
            let length = parent.text.attributed.length
            return length == 0 ? nil : NSRange(location: min(parent.text.opening(place), length - 1), length: 1)
        }

        func opened(_ offset: Int) {
            place = offset
            passing = nil
        }

        /// The user scrolled to an offset of the screen.
        func read(_ offset: Int) {
            place = parent.text.source(offset)
            passing = nil
            parent.onRead(place)
        }

        /// Tells the scroll bar what is on the screen, once the text there is laid out.
        func moved(_ visible: @escaping () -> Range<Int>?) {
            guard showing == nil else { return }
            showing = Task {
                showing = nil
                if let visible = visible() { parent.scroll.shows(visible, of: parent.text.attributed.length) }
            }
        }

        init(_ parent: ReaderTextView) { self.parent = parent }
    }

    /// Brings the storage up to date, and says where to scroll, if anywhere.
    func update(_ storage: NSTextStorage, _ state: State) -> NSRange? {
        let old = state.parent
        let isNewText = state.isNew || old.text !== text
        state.parent = self
        state.isNew = false
        if isNewText { storage.setAttributedString(text.attributed) }
        // Only what changed: a change of the whole text would lay it out again, and lose a selection.
        let before = isNewText ? [] : Set(old.notes)
        let now = Set(notes)
        if before != now {
            storage.beginEditing()
            let fits = { (range: NSRange) in range.length > 0 && NSMaxRange(range) <= storage.length }
            for range in before.subtracting(now).map(text.shown) where fits(range) {
                storage.removeAttribute(.underlineStyle, range: range)
                storage.removeAttribute(.underlineColor, range: range)
            }
            // All of them: one that is gone may have shared words with one that stays.
            for range in now.map(text.shown) where fits(range) {
                let color = PlatformColor.systemYellow
                storage.addAttributes([.underlineStyle: NSUnderlineStyle.thick.rawValue, .underlineColor: color], range: range)
            }
            storage.endEditing()
        }
        guard isNewText || old.jump != jump, storage.length > 0 else { return nil }
        state.opened(jump.offset)
        return state.target
    }

    /// The selection as a range of the text, without the white space around it; none when nothing else is left.
    func noteRange(_ selection: NSRange) -> NSRange? {
        let range = text.source(selection)
        let string = text.source.text as NSString
        let content = CharacterSet.whitespacesAndNewlines.inverted
        guard range.length > 0, NSMaxRange(range) <= string.length else { return nil }
        let first = string.rangeOfCharacter(from: content, range: range)
        let last = string.rangeOfCharacter(from: content, options: .backwards, range: range)
        guard first.location != NSNotFound else { return nil }
        let trimmed = NSRange(location: first.location, length: NSMaxRange(last) - first.location)
        // A note belongs to one chapter.
        guard let chapter = text.chapter(at: trimmed.location), NSMaxRange(trimmed) <= Int(chapter.end) else { return nil }
        return trimmed
    }

    /// Reads from the view itself, so that a test sees what the user does. `y` is the reading line in the container.
    func probe(_ storage: NSTextStorage, _ manager: NSTextLayoutManager?, y: @escaping () -> CGFloat) {
        guard Self.isTested else { return }
        Task {
            // A change of the attributes takes the layout away until the next pass.
            manager?.textViewportLayoutController.layoutViewport()
            guard let line = manager?.nearestOffset(to: CGPoint(x: 1, y: y() + 1)) else { return }
            var notes: [String] = []
            let whole = NSRange(location: 0, length: storage.length)
            storage.enumerateAttribute(.underlineStyle, in: whole) { value, range, _ in
                guard value != nil else { return }
                notes.append("\(text.source(range.location)) \((storage.string as NSString).substring(with: range))")
            }
            onProbe("line \(text.source(line)); notes: \(notes.joined(separator: ", "))")
        }
    }

    /// AppKit can still change the heights after a place was opened. A few passes over what is on the screen settle it.
    static func settle(_ adjust: @escaping () -> Bool) -> Task<Void, Never> {
        Task {
            for _ in 0..<4 {
                await Task.yield()
                guard !Task.isCancelled, adjust() else { return }
            }
        }
    }
}
