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

    /// How high a place is, exactly: the heights of the text before it are only guessed until it is laid out.
    func lineAfterLayout(of range: NSTextRange) -> CGRect? {
        let started = ContinuousClock.now
        if let start = textContentManager?.documentRange.location {
            NSTextRange(location: start, end: range.endLocation).map(ensureLayout)
        }
        let time = ContinuousClock.now - started
        logger.notice("laid out the text before a place in \(time, privacy: .public)")
        return firstLine(of: range)
    }

    func firstLine(of range: NSTextRange) -> CGRect? {
        var line: CGRect?
        enumerateTextSegments(in: range, type: .standard) { _, rect, _, _ in
            if !rect.isNull { line = rect }
            return false
        }
        return line
    }

    /// The offset nearest to a point, also beside the text, between its lines and below it.
    func nearestOffset(to point: CGPoint) -> Int? {
        guard let content = textContentManager else { return nil }
        let whole = content.documentRange
        guard let fragment = textLayoutFragment(for: point), let element = fragment.textElement?.elementRange else {
            // Below a text that ends above the reading line.
            let isBelow = point.y >= usageBoundsForTextContainer.maxY
            return isBelow ? content.offset(from: whole.location, to: whole.endLocation) : nil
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
        /// The place at the reading line, in the text: the one that was opened, or read to since.
        private var place = 0

        /// It on the screen.
        var target: NSRange? {
            let length = parent.text.attributed.length
            return length == 0 ? nil : NSRange(location: min(parent.text.opening(place), length - 1), length: 1)
        }

        func opened(_ offset: Int) { place = offset }

        /// The user scrolled to an offset of the screen.
        func read(_ offset: Int) {
            place = parent.text.source(offset)
            parent.onRead(place)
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

    /// A far jump changes the guessed heights around it. A few passes over what is on the screen settle the place.
    static func settle(_ adjust: @escaping () -> Bool) -> Task<Void, Never> {
        Task {
            for _ in 0..<4 {
                await Task.yield()
                guard !Task.isCancelled, adjust() else { return }
            }
        }
    }
}
