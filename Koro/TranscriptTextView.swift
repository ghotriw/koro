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

/// Every range refers to UTF-16 in the rendered Markdown, including word and note callbacks.
struct TranscriptTextView {
    let text: String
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
    var onWordTapped: (NSRange) -> Void
    /// Called from the selection menu with the selected range (displayed-text offsets) and its text.
    var onAddNote: (NSRange, String) -> Void = { _, _ in }
    /// Playback keys pressed while the transcript has keyboard focus (macOS).
    var onPlaybackKey: (PlaybackKey) -> Void = { _ in }
    /// Without audio those keys keep their usual meaning in the text view.
    var handlesPlaybackKeys = true

    enum PlaybackKey {
        case togglePlayback, skipBackward, skipForward
    }

    func addNote(in text: NSString, range: NSRange) {
        guard range.fits(in: text.length) else { return }
        let selected = text.substring(with: range) as NSString
        let content = CharacterSet.whitespacesAndNewlines.inverted
        let first = selected.rangeOfCharacter(from: content)
        guard first.location != NSNotFound else { return }
        let last = selected.rangeOfCharacter(from: content, options: .backwards)
        let trimmed = NSRange(location: range.location + first.location, length: NSMaxRange(last) - first.location)
        onAddNote(trimmed, text.substring(with: trimmed))
    }

    @MainActor
    class Renderer: NSObject {
        var parent: TranscriptTextView
        var lastUserInteraction = Date.distantPast
        var isInteracting = false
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
        allowsPlaybackFollowing: Bool = true,
        reveal: (NSRange) -> Void
    ) {
        let previous = coordinator.parent
        let rebuild =
            !coordinator.hasRendered || previous.fontSize != fontSize || previous.lineSpacing != lineSpacing
            || previous.fontDesign != fontDesign || previous.fontWeight != fontWeight
            || previous.textOpacity != textOpacity || previous.text != text
        if previous.text != text { coordinator.hasRevealedWord = false }
        // A note opened before the first render has no ID change to announce it.
        let navigateToNote =
            previous.noteNavigationID != noteNavigationID
            || (!coordinator.hasRendered && noteNavigationRange != nil)
        coordinator.parent = self
        coordinator.hasRendered = true

        if rebuild {
            storage.setAttributedString(
                MarkdownTextHelper.attributedString(
                    from: text,
                    fontSize: fontSize,
                    fontDesign: fontDesign, fontWeight: fontWeight,
                    lineSpacing: lineSpacing,
                    textOpacity: textOpacity
                ))
        }

        let colorChanged = previous.highlightColor != highlightColor
        // Note underlines: a different attribute from the active-word background, so the two never clash.
        // Only the ranges that changed are touched: a full-text attribute edit makes TextKit 2
        // re-lay out the whole document (scroll jumps) and can drop a selection in progress.
        if rebuild || colorChanged || previous.noteRanges != noteRanges {
            let old = Set((rebuild ? [] : previous.noteRanges).filter { $0.fits(in: storage.length) })
            let new = Set(noteRanges.filter { $0.fits(in: storage.length) })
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
        if updateHighlight || styleChanged || previous.noteRanges != noteRanges {
            let next = activeRange.flatMap { $0.fits(in: storage.length) ? $0 : nil }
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
        let noteTarget = navigateToNote ? noteNavigationRange.flatMap { $0.fits(in: storage.length) ? $0 : nil } : nil
        guard updateHighlight || navigateToNote, let range = coordinator.highlightedRange ?? noteTarget else { return }

        // Selections and manual scrolling pause only automatic playback following.
        let canFollow =
            allowsPlaybackFollowing && !coordinator.isInteracting
            && Date().timeIntervalSince(coordinator.lastUserInteraction) > 3
        if navigateToNote || canFollow {
            reveal(range)
            coordinator.hasRevealedWord = true
        }
    }
}

extension NSRange {
    func fits(in count: Int) -> Bool {
        location >= 0 && location <= count && length > 0 && length <= count - location
    }
}
