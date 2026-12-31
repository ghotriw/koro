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
    /// finds the view where it should be and says that nothing moved. With all of the text laid out there is nothing to guess,
    /// and `relocateViewport` would only forget the heights before the place.
    func approach(_ range: NSTextRange, isLaidOut: Bool = false, _ scroll: (CGFloat) -> Bool) {
        let started = ContinuousClock.now
        let viewport = textViewportLayoutController
        let isFar = !isLaidOut && viewport.viewportRange?.intersects(range) != true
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

    /// Behind a word, as high as its letters and not as its line.
    func background(of range: NSRange, origin: CGPoint) -> CGPath? {
        guard let storage = (textContentManager as? NSTextContentStorage)?.textStorage,
            range.length > 0, NSMaxRange(range) <= storage.length, let word = textRange(range),
            let font = storage.attribute(.font, at: range.location, effectiveRange: nil) as? PlatformFont
        else { return nil }
        let path = CGMutablePath()
        let size = font.pointSize
        let above = font.capHeight + size * 0.13
        let below = max(-font.descender, size * 0.2) + size * 0.04
        enumerateTextSegments(in: word, type: .standard) { _, segment, baseline, _ in
            guard !segment.isEmpty else { return true }
            let rect = CGRect(
                x: origin.x + segment.minX - size * 0.1, y: origin.y + segment.minY + baseline - above,
                width: segment.width + size * 0.2, height: above + below)
            path.addRoundedRect(in: rect, cornerWidth: size * 0.16, cornerHeight: size * 0.16)
            return true
        }
        return path.isEmpty ? nil : path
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
        let index = line.characterIndex(for: CGPoint(x: inside.x - bounds.minX, y: inside.y - bounds.minY))
        if index != NSNotFound { return start + index }
        // Beside a centered line TextKit may find no character.
        return start + (inside.x < bounds.midX ? line.characterRange.location : NSMaxRange(line.characterRange))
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

/// The part of a text that a view holds, in whole paragraphs. Offsets are those on the screen, in the whole text.
nonisolated struct TextWindow: Equatable {
    private(set) var range = 0..<0
    private var length = 0

    init() {}

    /// The whole text without a `reach`, else as much on each side of a place.
    init(around offset: Int, reach: Int?, in text: NSString) {
        length = text.length
        range = 0..<length
        guard let reach, length > 2 * reach else { return }
        let start = max(0, min(offset, length) - reach)
        let end = min(length, max(0, offset) + reach)
        range = text.paragraphRange(for: NSRange(location: start, length: 0)).location
            ..< (end == length ? length : NSMaxRange(text.paragraphRange(for: NSRange(location: end, length: 0))))
    }

    /// Whether a place has that much of the text on each side of it, or all there is.
    func holds(_ offset: Int, margin: Int) -> Bool {
        (range.lowerBound == 0 || offset - range.lowerBound >= margin)
            && (range.upperBound == length || range.upperBound - offset >= margin)
    }

    /// In the storage of the view, as far as it is there.
    func stored(_ shown: NSRange) -> NSRange? {
        let start = max(shown.location, range.lowerBound), end = min(NSMaxRange(shown), range.upperBound)
        return start < end ? NSRange(location: start - range.lowerBound, length: end - start) : nil
    }

    func shown(_ stored: Int) -> Int { stored + range.lowerBound }
    func shown(_ stored: NSRange) -> NSRange { NSRange(location: shown(stored.location), length: stored.length) }
}

/// The text of a reader in a view of the system. Offsets in and out are those of `ShownText.source`.
struct ReaderTextView {
    let text: ShownText
    /// Drawn underlined.
    let notes: [NSRange]
    /// The word that is spoken, drawn on a background.
    var word: NSRange?
    /// What the text goes along with; none when it stays where it is.
    var follow: NSRange?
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

    /// How much of the text is in the view on each side of the place. TextKit goes through all paragraphs before the
    /// screen for each one that comes in at the top while the user scrolls back: in a long book that takes longer than a
    /// frame. The Mac has the whole text.
    #if os(iOS)
        static let reach: Int? = 60_000
    #else
        static let reach: Int? = nil
    #endif

    final class State {
        var parent: ReaderTextView
        private(set) var window = TextWindow()
        /// All of the window is laid out, so no height in it is a guess.
        var isLaidOut = false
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

        /// Puts the part of the text around a place into the view, with its notes. This takes the selection away.
        func fill(_ storage: NSTextStorage, around offset: Int, reach: Int? = ReaderTextView.reach) {
            let text = parent.text.attributed
            window = TextWindow(around: offset, reach: reach, in: text.string as NSString)
            refill(storage)
        }

        /// The same part again, with nothing known of its layout.
        func refill(_ storage: NSTextStorage) {
            let text = parent.text.attributed
            isLaidOut = false
            let isWhole = window.range.count == text.length
            storage.beginEditing()
            storage.setAttributedString(isWhole ? text : text.attributedSubstring(from: NSRange(window.range)))
            underline(parent.notes, in: storage)
            storage.endEditing()
        }

        func underline(_ notes: some Sequence<NSRange>, in storage: NSTextStorage) {
            let color = PlatformColor(.koroAccent)
            for range in notes.map(parent.text.shown).compactMap(window.stored) {
                storage.addAttributes(
                    [.underlineStyle: NSUnderlineStyle.thick.rawValue, .underlineColor: color], range: range)
            }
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

        // Following the sound.

        /// Set by the view: brings a range of the screen to the reading line, softly when it is near.
        var reveal: (NSRange) -> Void = { _ in }
        /// Set by the view: the user holds the text, or has selected some of it.
        var isBusy: () -> Bool = { false }
        /// The user moved or touched the text, so for a moment it does not go along.
        private var lastTouch: ContinuousClock.Instant?
        private var returning: Task<Void, Never>?
        /// Where it went along last.
        private var reached: NSRange?
        var hold = Duration.seconds(3)

        func touched() {
            lastTouch = .now
            comeBack()
        }

        /// The sound went on.
        fileprivate func followed(isJump: Bool) {
            guard let follow = parent.follow else {
                returning?.cancel()
                returning = nil
                return
            }
            if isJump {
                // The user was taken elsewhere, and sees that first.
                if NSLocationInRange(place, follow) { lastTouch = nil } else { return touched() }
            }
            if returning != nil { return }
            if isBusy() || lastTouch.map({ .now - $0 < hold }) == true { return comeBack() }
            goAlong()
        }

        /// Also when no other word comes, in a silence.
        private func comeBack() {
            // To a place without a word, as in a chapter that waits for its audio, it goes only once.
            guard returning == nil, let follow = parent.follow, parent.word != nil || follow != reached else { return }
            returning = Task { [weak self] in
                while !Task.isCancelled, let self {
                    // The moment begins when the text is let go.
                    if isBusy() { lastTouch = .now }
                    let rest = lastTouch.map { hold - (.now - $0) } ?? .zero
                    guard rest > .zero else {
                        returning = nil
                        return goAlong()
                    }
                    try? await Task.sleep(for: min(rest, .milliseconds(500)))
                }
            }
        }

        private func goAlong() {
            guard let follow = parent.follow else { return }
            lastTouch = nil
            reached = follow
            place = follow.location
            passing = nil
            if let target { reveal(target) }
        }

        /// The word on the screen, as far as it is in the storage.
        var storedWord: NSRange? { parent.word.map(parent.text.shown).flatMap(window.stored) }

        init(_ parent: ReaderTextView) {
            self.parent = parent
            parent.scroll.displayedSample = { [weak self] in
                guard let self else { return nil }
                return ReaderStyle.sample(self.parent.text.source.text, at: self.place)
            }
        }
    }

    /// Brings the storage up to date, and says where to scroll, if anywhere: a range of the whole text on the screen.
    func update(_ storage: NSTextStorage, _ state: State) -> NSRange? {
        let old = state.parent
        let isNewText = state.isNew || old.text !== text
        state.parent = self
        state.isNew = false
        let isJump = isNewText || old.jump != jump
        if isJump { state.opened(jump.offset) }
        // After this update, which can still change where everything is.
        if isJump || old.follow != follow { Task { state.followed(isJump: isJump) } }
        let place = state.target?.location ?? 0
        if isNewText || isJump && !state.window.holds(place, margin: (Self.reach ?? 0) / 2) {
            state.fill(storage, around: place)
        } else if old.notes != notes {
            // Only what changed, and each by itself: TextKit forgets the layout from the first to the last change of an edit.
            let before = Set(old.notes), now = Set(notes)
            let gone = before.subtracting(now)
            for range in gone.map(text.shown).compactMap(state.window.stored) {
                storage.removeAttribute(.underlineStyle, range: range)
                storage.removeAttribute(.underlineColor, range: range)
            }
            // One that is gone may have shared words with one that stays.
            let shared = now.intersection(before).filter { note in gone.contains { $0.intersection(note) != nil } }
            state.underline(now.subtracting(before).union(shared), in: storage)
            state.isLaidOut = false
        }
        guard isJump, storage.length > 0 else { return nil }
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
    func probe(
        _ storage: NSTextStorage, _ manager: NSTextLayoutManager?, in window: TextWindow = TextWindow(), y: @escaping () -> CGFloat
    ) {
        guard Self.isTested else { return }
        Task {
            // A change of the attributes takes the layout away until the next pass.
            manager?.textViewportLayoutController.layoutViewport()
            guard let line = manager?.nearestOffset(to: CGPoint(x: 1, y: y() + 1)) else { return }
            var notes: [String] = []
            let whole = NSRange(location: 0, length: storage.length)
            storage.enumerateAttribute(.underlineStyle, in: whole) { value, range, _ in
                guard value != nil else { return }
                notes.append("\(text.source(window.shown(range.location))) \((storage.string as NSString).substring(with: range))")
            }
            onProbe("line \(text.source(window.shown(line))); notes: \(notes.joined(separator: ", "))")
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
