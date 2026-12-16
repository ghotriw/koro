import SwiftUI

#if os(macOS)
    typealias ReaderFontDescriptor = NSFontDescriptor
    typealias ReaderColor = NSColor
#else
    typealias ReaderFontDescriptor = UIFontDescriptor
    typealias ReaderColor = UIColor
#endif

enum ReaderFontDesign: String, CaseIterable, Identifiable {
    case standard = "Standard"
    case serif = "Serif"
    case monospaced = "Monospaced"
    case rounded = "Rounded"
    var id: String { self.rawValue }

    var uiFontDesign: ReaderFontDescriptor.SystemDesign {
        switch self {
        case .standard: return .default
        case .serif: return .serif
        case .monospaced: return .monospaced
        case .rounded: return .rounded
        }
    }
}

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
    let textOpacity: Double
    let highlightColor: HighlightColor
    /// Ranges of saved notes, drawn underlined.
    var noteRanges: [NSRange] = []
    var onWordTapped: (NSRange) -> Void
    /// Called from the selection menu with the selected range (displayed-text offsets) and its text.
    var onAddNote: (NSRange, String) -> Void = { _, _ in }
    /// Playback keys pressed while the transcript has keyboard focus (macOS).
    var onPlaybackKey: (PlaybackKey) -> Void = { _ in }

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
        var hasRendered = false

        init(_ parent: TranscriptTextView) {
            self.parent = parent
        }
    }

    @MainActor
    func render(
        in storage: NSTextStorage,
        coordinator: Renderer,
        allowsPlaybackFollowing: Bool = true,
        reveal: (NSRange) -> Void
    ) {
        let previous = coordinator.parent
        let rebuild =
            !coordinator.hasRendered || previous.fontSize != fontSize || previous.lineSpacing != lineSpacing
            || previous.fontDesign != fontDesign || previous.textOpacity != textOpacity || previous.text != text
        coordinator.parent = self
        coordinator.hasRendered = true

        if rebuild {
            storage.setAttributedString(
                MarkdownTextHelper.attributedString(
                    from: text,
                    fontSize: fontSize,
                    fontDesign: fontDesign,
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

        let navigateToNote = previous.noteNavigationID != noteNavigationID
        let updateHighlight = rebuild || previous.activeRange != activeRange || colorChanged
        guard updateHighlight || navigateToNote else { return }
        if updateHighlight, !rebuild, let old = previous.activeRange, old.fits(in: storage.length) {
            storage.removeAttribute(.backgroundColor, range: old)
        }
        guard let range = activeRange, range.fits(in: storage.length) else { return }
        if updateHighlight {
            storage.addAttribute(.backgroundColor, value: highlightColor.uiColor.withAlphaComponent(0.4), range: range)
        }

        // Selections and manual scrolling pause only automatic playback following.
        let canFollow =
            allowsPlaybackFollowing && !coordinator.isInteracting
            && Date().timeIntervalSince(coordinator.lastUserInteraction) > 3
        if navigateToNote || canFollow {
            reveal(range)
        }
    }
}

extension NSRange {
    fileprivate func fits(in count: Int) -> Bool {
        location >= 0 && location <= count && length > 0 && length <= count - location
    }
}
