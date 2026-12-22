import BookImport
import SwiftUI

#if os(macOS)
    typealias ReaderColor = NSColor
#else
    typealias ReaderColor = UIColor
#endif

enum HighlightColor: String, CaseIterable, Identifiable {
    case yellow = "Yellow"
    case blue = "Blue"
    case green = "Green"
    case pink = "Pink"
    case purple = "Purple"

    var id: String { self.rawValue }

    var uiColor: ReaderColor {
        switch self {
        case .yellow: return .systemYellow
        case .blue: return .systemBlue
        case .green: return .systemGreen
        case .pink: return .systemPink
        case .purple: return .systemPurple
        }
    }
}

/// Why the reader reveals a place. It decides how much text is laid out first.
enum RevealReason: Equatable {
    /// Opening, restoring, a note, a rebuild: the place can be anywhere, so the text before it is laid out.
    case jump
    /// Only the spoken word moved.
    case follow

    /// `follow` when only the active word moved and nothing was rebuilt, opened or navigated to.
    static func choose(rebuilt: Bool, opening: Bool, navigatedToNote: Bool, activeWordMoved: Bool) -> RevealReason {
        activeWordMoved && !rebuilt && !opening && !navigatedToNote ? .follow : .jump
    }

    /// What to lay out before revealing `word`, in UTF-16 offsets. The viewport's text is laid out already, so
    /// layout that continues from it places the word exactly: a followed word inside the viewport needs only its
    /// own range, one after it, up to one viewport length past its end (included), the text from the viewport's end
    /// through the word. Every other case needs the text before the word: a jump, no viewport, or a word before the
    /// viewport or farther after it, whose place depends on text that is not laid out.
    static func layout(reason: RevealReason, word: NSRange, viewport: NSRange?) -> RevealLayout {
        guard reason == .follow, let viewport, viewport.length > 0, word.location >= viewport.location,
            word.location <= NSMaxRange(viewport) + viewport.length
        else { return .prefix }
        let start = min(word.location, NSMaxRange(viewport))
        return .range(NSRange(location: start, length: max(NSMaxRange(word), start) - start))
    }
}

/// Where the view scrolls. Highlighting a word never moves the view by itself: the target comes from the caller's
/// navigation, from the place the view opens at or, only while it follows playback, from the spoken word.
enum ScrollTarget: Equatable {
    /// An explicit navigation by the user: a note, a contents item, a neighbouring chapter.
    case navigation(NSRange)
    /// The place the view opens at.
    case place(NSRange)
    /// The spoken word, while following.
    case word(NSRange)

    var range: NSRange {
        switch self {
        case .navigation(let range), .place(let range), .word(let range): range
        }
    }

    /// The first of: a navigation, the opening place, the word when following. Each is nil when there is none now:
    /// a navigation only on the render that announces it, a place only on the render that opens, a word only on the
    /// render that moves it.
    static func choose(navigation: NSRange?, place: NSRange?, word: NSRange?, following: Bool) -> ScrollTarget? {
        if let navigation { return .navigation(navigation) }
        if let place { return .place(place) }
        if following, let word { return .word(word) }
        return nil
    }
}

/// The layout a reveal needs first (`RevealReason.layout`).
enum RevealLayout: Equatable {
    /// Lay out this range only.
    case range(NSRange)
    /// Lay out the text from the start of the document through the word.
    case prefix
}

/// Every range refers to UTF-16 in the projection's text, including word and note callbacks. The attributed
/// string equals that text exactly.
struct TranscriptTextView {
    let projection: TextProjection
    var activeRange: NSRange?
    var noteNavigationID = 0
    let fontSize: Double
    let lineSpacing: Double
    let fontDesign: ReaderFontDesign
    var fontWeight: ReaderFontWeight = .regular
    let textOpacity: Double
    let highlightColor: HighlightColor
    var highlightedTextOpacity = 1.0
    var invertHighlightedText = false
    /// The note last navigated to: revealed when there is no spoken word to show instead.
    var noteNavigationRange: NSRange?
    /// Ranges of saved notes, drawn underlined.
    var noteRanges: [NSRange] = []
    /// Whether the view keeps the spoken word in sight. Without it the word is highlighted and the view stays where it
    /// is. Today's reader always follows; the pause after a touch (`render`) applies on top of it.
    var following = true
    /// Where playback is when no word is spoken there yet, such as a chapter it just entered. A new one is followed
    /// once, like a word.
    var followRange: NSRange?
    /// The displayed text of a caller that has its own rules for image lines (a book built of chapters). Nil: derived
    /// from `imagePlacements` as for a single chapter.
    var displayMap: DisplayMap?
    var onWordTapped: (NSRange) -> Void
    /// A tap at a character of the text (a projection offset, with a small tolerance around the glyph), asked before
    /// the tap looks for a word. True when it was used, for instance by a note reference whose label has no word.
    var onCharacterTapped: (Int) -> Bool = { _ in false }
    /// Images shown as lines of display text. Not part of the projection: every range in and out of this view stays
    /// in the projection's coordinates.
    var imagePlacements: [ImagePlacement] = []
    /// Presentation of a book chapter's blocks (headings, quotes, lists). Empty for Markdown. Only attributes: the
    /// string stays equal to the projection's text.
    var blockStyles: [ReaderBlockStyle] = []
    /// Where to open when nothing is spoken and no note is shown: an offset in the text, revealed on the first
    /// render and again when the text changes.
    var restoreOffset: Int?
    /// The user began to scroll: a place reported before is only passed. `onVisibleOffset` follows when it stops.
    var onScrollStarted: () -> Void = {}
    /// The text offset at the reveal line (a third of the way down) once the user has scrolled. A restored place
    /// is revealed at the same line, so saving and restoring do not drift.
    var onVisibleOffset: (Int) -> Void = { _ in }
    /// The view went back to the spoken word after the user had moved or touched it. Called after the update.
    var onReturnedToWord: () -> Void = {}
    /// The text offset at the reveal line once the view has been still after any move, whatever caused it: the
    /// user's scrolling, a jump, a restore, following. Not a reading place: it also reports a place the user only
    /// was taken to.
    var onShownOffset: (Int) -> Void = { _ in }
    /// Whether a selection, as the note it would become (projection offsets, trimmed of white space), may be added.
    /// "Add to Notes" is not offered otherwise.
    var allowsNote: (NSRange) -> Bool = { _ in true }
    /// Called from the selection menu with the selected range (projection offsets) and its text.
    var onAddNote: (NSRange, String) -> Void = { _, _ in }
    /// Playback keys pressed while the transcript has keyboard focus (macOS).
    var onPlaybackKey: (PlaybackKey) -> Void = { _ in }
    /// Without audio those keys keep their usual meaning in the text view.
    var handlesPlaybackKeys = true

    enum PlaybackKey {
        case togglePlayback, skipBackward, skipForward
    }

    /// The mapping between the projection's text and the displayed one.
    var display: DisplayMap { displayMap ?? DisplayMap(imagePlacements, textLength: projection.text.utf16.count) }

    /// Whether the view moved since an interaction began. Without a baseline it did (a live scroll reports its own).
    static func scrolled(from baseline: CGPoint?, to origin: CGPoint?) -> Bool {
        guard let baseline, let origin else { return true }
        return baseline != origin
    }

    /// A tap on a word, in displayed coordinates; a tap on an image line is ignored.
    func wordTapped(_ range: NSRange) {
        let map = display
        guard let start = map.projectionOffset(range.location),
            let end = map.projectionOffset(range.location + max(range.length - 1, 0))
        else { return }
        onWordTapped(NSRange(location: start, length: end - start + (range.length > 0 ? 1 : 0)))
    }

    /// A tap at a displayed character offset. False inside an image line or when nothing used it.
    func characterTapped(_ offset: Int) -> Bool {
        guard let offset = display.projectionOffset(offset) else { return false }
        return onCharacterTapped(offset)
    }

    /// The offset at the reveal line, reported in projection coordinates.
    func visibleOffset(_ offset: Int) { onVisibleOffset(display.clampedProjectionOffset(offset)) }

    /// The same offset, for the shown place.
    func shownOffset(_ offset: Int) { onShownOffset(display.clampedProjectionOffset(offset)) }

    /// Selected text becomes a note over projected text only: an image line in the selection is left out.
    func addNote(displayedRange range: NSRange) {
        let text = projection.text as NSString
        addNote(in: text, range: display.projection(range))
    }

    /// Whether "Add to Notes" is offered for a selection in displayed coordinates.
    func canAddNote(displayedRange range: NSRange) -> Bool {
        let text = projection.text as NSString
        guard let note = Self.noteRange(in: text, range: display.projection(range)) else { return false }
        return allowsNote(note)
    }

    func addNote(in text: NSString, range: NSRange) {
        guard let trimmed = Self.noteRange(in: text, range: range), allowsNote(trimmed) else { return }
        onAddNote(trimmed, text.substring(with: trimmed))
    }

    /// The selection without the white space around it; nil when nothing else is left or it does not fit the text.
    static func noteRange(in text: NSString, range: NSRange) -> NSRange? {
        guard range.fits(in: text.length) else { return nil }
        let selected = text.substring(with: range) as NSString
        let content = CharacterSet.whitespacesAndNewlines.inverted
        let first = selected.rangeOfCharacter(from: content)
        guard first.location != NSNotFound else { return nil }
        let last = selected.rangeOfCharacter(from: content, options: .backwards)
        return NSRange(location: range.location + first.location, length: NSMaxRange(last) - first.location)
    }

    @MainActor
    class Renderer: NSObject {
        var parent: TranscriptTextView
        var lastUserInteraction = Date.distantPast { didSet { scheduleReturn() } }
        var isInteracting = false { didSet { if isInteracting != oldValue { scheduleReturn() } } }
        /// The text still moves after the finger was lifted (iOS).
        var isCoasting = false { didSet { if isCoasting != oldValue { scheduleReturn() } } }
        var hasSelection = false {
            didSet {
                guard hasSelection != oldValue else { return }
                // The hold starts when the selection is cleared.
                if hasSelection { scheduleReturn() } else { lastUserInteraction = Date() }
            }
        }
        /// When the view last went to the spoken word.
        var lastFollowed = Date.distantPast
        /// A `followRange` the view has not gone to yet, in displayed coordinates.
        var pendingFollow: NSRange?
        /// Takes the view to a displayed range; false when the view is gone.
        var reveal: (NSRange) -> Bool = { _ in false }
        /// One sleep until the hold ends, replaced when the user touches the view again.
        private(set) var returning: (due: Date, task: Task<Void, Never>)?
        var holdSeconds: TimeInterval = 3

        /// The user moved or touched the view since it last went to the word, or playback went elsewhere.
        private var isAway: Bool { pendingFollow != nil || lastUserInteraction > lastFollowed }

        var canFollow: Bool {
            !hasSelection && !isInteracting && !isCoasting
                && Date().timeIntervalSince(lastUserInteraction) > holdSeconds
        }

        func followed() {
            if isAway {
                // Not during the view update this runs in.
                Task { [weak self] in self?.parent.onReturnedToWord() }
            }
            pendingFollow = nil
            lastFollowed = Date()
            scheduleReturn()
        }

        /// Goes back to the word when the hold ends, also when no further word comes: on a pause or in a silence. While
        /// the user holds or selects the text nothing waits; letting go schedules it again.
        func scheduleReturn() {
            guard parent.following, isAway, !isInteracting, !isCoasting, !hasSelection, returnTarget != nil else {
                returning?.task.cancel()
                returning = nil
                return
            }
            let due = lastUserInteraction.addingTimeInterval(holdSeconds)
            guard returning?.due != due else { return }
            returning?.task.cancel()
            let task = Task { [weak self] in
                // A moment more, so that the hold is over by then.
                try? await Task.sleep(for: .seconds(max(0, due.timeIntervalSinceNow) + 0.01))
                guard !Task.isCancelled else { return }
                self?.returnToWord()
            }
            returning = (due, task)
        }

        private var returnTarget: NSRange? { highlightedRange ?? pendingFollow }

        private func returnToWord() {
            returning = nil
            guard parent.following, isAway, canFollow, let target = returnTarget, reveal(target) else { return }
            followed()
        }

        var highlightedRange: NSRange?
        var highlightScheme: ColorScheme?
        #if os(macOS)
            var baseTextColor: NSColor?
        #endif
        var hasRendered = false
        // The session can supply the restored word after the first render.
        var hasRevealedWord = false

        init(_ parent: TranscriptTextView) {
            self.parent = parent
        }
    }

    @MainActor
    func render(
        in storage: NSTextStorage,
        coordinator: Renderer,
        layoutManager: NSTextLayoutManager? = nil,
        scheme: ColorScheme = .light,
        reveal: (NSRange, RevealReason) -> Void
    ) {
        let previous = coordinator.parent
        let opening = !coordinator.hasRendered || previous.projection != projection
        let rebuild =
            !coordinator.hasRendered || previous.fontSize != fontSize || previous.lineSpacing != lineSpacing
            || previous.fontDesign != fontDesign || previous.fontWeight != fontWeight
            || previous.textOpacity != textOpacity || previous.projection != projection
            || previous.imagePlacements != imagePlacements || previous.displayMap != displayMap
            || previous.blockStyles != blockStyles
        if previous.projection != projection { coordinator.hasRevealedWord = false }
        // A note opened before the first render has no ID change to announce it.
        let navigateToNote =
            previous.noteNavigationID != noteNavigationID
            || (!coordinator.hasRendered && noteNavigationRange != nil)
        coordinator.parent = self
        coordinator.hasRendered = true
        // The word, or whether the view follows it, may change below.
        defer { coordinator.scheduleReturn() }

        let map = display
        if rebuild {
            storage.setAttributedString(
                map.decorate(
                    MarkdownTextHelper.attributedString(
                        from: projection,
                        fontSize: fontSize,
                        fontDesign: fontDesign, fontWeight: fontWeight,
                        lineSpacing: lineSpacing,
                        textOpacity: textOpacity,
                        blocks: blockStyles
                    )))
        }
        // Everything below draws in displayed coordinates; callers' ranges are the projection's.
        let shownNotes = noteRanges.map(map.display)
        let shownActive = activeRange.map(map.display)
        let shownNavigation = noteNavigationRange.map(map.display)
        let shownRestore = restoreOffset.map { map.displayOffset($0) }

        let colorChanged = previous.highlightColor != highlightColor
        // Note underlines: a different attribute from the active-word background, so the two never clash.
        // Only the ranges that changed are touched: a full-text attribute edit makes TextKit 2
        // re-lay out the whole document (scroll jumps) and can drop a selection in progress.
        if rebuild || colorChanged || previous.noteRanges.map(map.display) != shownNotes {
            let old = Set((rebuild ? [] : previous.noteRanges.map(map.display)).filter { $0.fits(in: storage.length) })
            let new = Set(shownNotes.filter { $0.fits(in: storage.length) })
            let removed = colorChanged ? old : old.subtracting(new)
            // Re-add removed-range overlaps too: removing one note's underline must not erase another's.
            let toAdd =
                colorChanged
                ? new
                : new.filter { r in
                    !old.contains(r) || removed.contains { NSIntersectionRange($0, r).length > 0 }
                }
            if !removed.isEmpty || !toAdd.isEmpty {
                storage.beginEditing()
                for range in removed {
                    storage.removeAttribute(.underlineStyle, range: range)
                    storage.removeAttribute(.underlineColor, range: range)
                }
                for range in toAdd {
                    storage.addAttributes(
                        [
                            .underlineStyle: NSUnderlineStyle.thick.rawValue,
                            .underlineColor: highlightColor.uiColor.withAlphaComponent(0.7),
                        ], range: range)
                }
                storage.endEditing()
            }
        }

        let updateHighlight = rebuild || previous.activeRange != activeRange || colorChanged
        let styleChanged =
            previous.highlightedTextOpacity != highlightedTextOpacity
            || previous.invertHighlightedText != invertHighlightedText || coordinator.highlightScheme != scheme
        if updateHighlight || styleChanged || previous.noteRanges.map(map.display) != shownNotes {
            let next = shownActive.flatMap { $0.fits(in: storage.length) ? $0 : nil }
            let old = coordinator.highlightedRange
            let white = (scheme == .dark) != invertHighlightedText
            let ink: ReaderColor = white ? .white : .black
            let foreground = ink.withAlphaComponent(highlightedTextOpacity)
            #if os(macOS)
                // AppKit can keep displaying the initial rendering override. Only edit the
                // two word ranges, preserving the dynamic base color and Markdown attributes.
                if rebuild {
                    coordinator.baseTextColor =
                        storage.length > 0
                        ? storage.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor : nil
                } else if let old, old != next, old.fits(in: storage.length), let base = coordinator.baseTextColor {
                    storage.addAttribute(.foregroundColor, value: base, range: old)
                }
                if let next, rebuild || old != next || styleChanged {
                    storage.addAttribute(.foregroundColor, value: foreground, range: next)
                }
            #else
                if let manager = layoutManager {
                    if let old, old != next, old.fits(in: storage.length), let word = manager.textRange(for: old) {
                        manager.removeRenderingAttribute(.foregroundColor, for: word)
                    }
                    if let next, let word = manager.textRange(for: next) {
                        manager.addRenderingAttribute(.foregroundColor, value: foreground, for: word)
                    }
                    if old != nil || next != nil {
                        manager.textViewportLayoutController.layoutViewport()
                    }
                }
            #endif
            coordinator.highlightScheme = scheme
            coordinator.highlightedRange = next
        }
        let noteTarget = navigateToNote ? shownNavigation.flatMap { $0.fits(in: storage.length) ? $0 : nil } : nil
        // A saved reading place: the character at the offset, or the last one when the offset is the end.
        let placeTarget: NSRange? =
            opening && storage.length > 0
            ? shownRestore.map { NSRange(location: max(0, min($0, storage.length - 1)), length: 1) } : nil
        // The highlight is drawn above; where to scroll is a separate choice and never comes from it.
        if previous.followRange != followRange {
            coordinator.pendingFollow = followRange.map(map.display).flatMap { $0.fits(in: storage.length) ? $0 : nil }
        }
        let target = ScrollTarget.choose(
            navigation: noteTarget, place: placeTarget,
            word: updateHighlight ? coordinator.highlightedRange ?? coordinator.pendingFollow : nil,
            following: following)
        guard let target else { return }

        // Selections, manual scrolling and a place just opened pause only automatic playback following.
        var reveals = true
        if case .word = target {
            reveals = coordinator.canFollow
            if reveals { coordinator.followed() }
        } else if let word = coordinator.highlightedRange, NSLocationInRange(target.range.location, word) {
            // Taken to the spoken word: there is nothing to hold, and following goes on from here.
            coordinator.lastUserInteraction = .distantPast
            coordinator.pendingFollow = nil
        } else {
            coordinator.lastUserInteraction = Date()
        }
        if reveals {
            reveal(
                target.range,
                RevealReason.choose(
                    rebuilt: rebuild, opening: opening, navigatedToNote: navigateToNote,
                    activeWordMoved: previous.activeRange != activeRange))
            coordinator.hasRevealedWord = true
        }
    }
}

nonisolated extension NSRange {
    func fits(in count: Int) -> Bool {
        location >= 0 && location <= count && length > 0 && length <= count - location
    }
}
