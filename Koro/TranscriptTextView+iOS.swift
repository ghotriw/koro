#if os(iOS)
    import SwiftUI
    import os

    extension EnvironmentValues {
        @Entry fileprivate var readerInsets = EdgeInsets()
    }

    extension View {
        func readerSafeArea() -> some View {
            GeometryReader { geometry in
                self.environment(\.readerInsets, geometry.safeAreaInsets)
                    .ignoresSafeArea()
            }
        }
    }

    // SwiftUI can supply the restored word before the first usable layout.
    final class ReaderTextView: UITextView {
        private lazy var wordLayer: CAShapeLayer = {
            let shape = CAShapeLayer()
            layer.insertSublayer(shape, at: 0)
            return shape
        }()
        var highlightedRange: NSRange?
        var highlightColor: HighlightColor = .yellow

        func refreshHighlight() {
            let origin = CGPoint(x: textContainerInset.left, y: textContainerInset.top)
            let path = highlightedRange.flatMap { textLayoutManager?.highlightPath(for: $0, origin: origin) }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            wordLayer.fillColor =
                highlightColor.uiColor.resolvedColor(with: traitCollection).withAlphaComponent(0.4).cgColor
            if let rect = path?.boundingBox {
                wordLayer.bounds = rect
                wordLayer.position = CGPoint(x: rect.midX, y: rect.midY)
            }
            wordLayer.path = path
            CATransaction.commit()
        }

        var correction: Task<Void, Never>?
        var pendingReveal: (() -> Void)?

        func revealOffset(for rect: CGRect) -> CGFloat {
            let target = rect.minY + textContainerInset.top - bounds.height / 3
            let maximum = contentSize.height - bounds.height + adjustedContentInset.bottom
            return max(-adjustedContentInset.top, min(target, maximum))
        }

        var readerInsets = EdgeInsets() {
            didSet {
                if oldValue != readerInsets { setNeedsLayout() }
            }
        }

        private var previousTopInset: CGFloat = 0

        override func layoutSubviews() {
            let atStart = contentOffset.y <= -previousTopInset + 0.5
            // Keep the scroll surface behind the bar. UIKit may already account for part of it.
            let automaticTop = adjustedContentInset.top - contentInset.top
            let missingTop = max(0, readerInsets.top - automaticTop)
            if abs(contentInset.top - missingTop) > 0.5 {
                contentInset.top = missingTop
            }
            let automaticBottom = adjustedContentInset.bottom - contentInset.bottom
            let missingBottom = max(0, readerInsets.bottom - automaticBottom)
            if abs(contentInset.bottom - missingBottom) > 0.5 {
                contentInset.bottom = missingBottom
            }
            super.layoutSubviews()
            if previousTopInset != adjustedContentInset.top {
                previousTopInset = adjustedContentInset.top
                if atStart && !isTracking && !isDecelerating {
                    contentOffset.y = -previousTopInset
                }
            }
            defer { refreshHighlight() }
            guard window != nil, !bounds.isEmpty, contentSize.height > 0,
                let reveal = pendingReveal
            else { return }
            pendingReveal = nil
            reveal()
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            if pendingReveal != nil { setNeedsLayout() }
        }
    }

    extension TranscriptTextView: UIViewRepresentable {
        func makeUIView(context: Context) -> ReaderTextView {
            let textView = ReaderTextView(usingTextLayoutManager: true)
            textView.isEditable = false
            textView.isSelectable = true
            textView.backgroundColor = .clear

            textView.clipsToBounds = false
            textView.showsVerticalScrollIndicator = true
            textView.contentInsetAdjustmentBehavior = .always

            textView.textContainerInset = UIEdgeInsets(top: 10, left: 20, bottom: 10, right: 20)

            textView.delegate = context.coordinator

            let tapGesture = UITapGestureRecognizer(
                target: context.coordinator, action: #selector(Coordinator.handleTap(_:)))
            textView.addGestureRecognizer(tapGesture)

            // Passive observer: reports finger down/up without affecting other gestures.
            let touchObserver = TouchObserverGestureRecognizer {
                [weak coordinator = context.coordinator, weak textView] isDown in
                if isDown {
                    textView?.correction?.cancel()
                    textView?.pendingReveal = nil
                }
                guard let coordinator else { return }
                coordinator.isInteracting = isDown
                coordinator.lastUserInteraction = Date()
            }
            touchObserver.delegate = context.coordinator
            textView.addGestureRecognizer(touchObserver)

            return textView
        }

        func updateUIView(_ uiView: ReaderTextView, context: Context) {
            uiView.readerInsets = context.environment.readerInsets
            let initialLayout = !context.coordinator.hasRendered || context.coordinator.parent.projection != projection
            let navigating = context.coordinator.parent.noteNavigationID != noteNavigationID
            if initialLayout || navigating || context.coordinator.parent.activeRange != activeRange {
                uiView.correction?.cancel()
                uiView.pendingReveal = nil
            }
            render(
                in: uiView.textStorage,
                coordinator: context.coordinator,
                layoutManager: uiView.textLayoutManager, scheme: context.environment.colorScheme,
                allowsPlaybackFollowing: uiView.selectedRange.length == 0 && !uiView.isDragging
                    && !uiView.isDecelerating
            ) { range, reason in
                if initialLayout || uiView.window == nil || uiView.bounds.isEmpty || uiView.contentSize.height <= 0 {
                    uiView.pendingReveal = { [weak uiView] in
                        guard let uiView else { return }
                        scrollToRange(range, reason: .jump, in: uiView, animated: false)
                    }
                    uiView.setNeedsLayout()
                } else {
                    uiView.pendingReveal = nil
                    scrollToRange(
                        range, reason: reason, in: uiView, animated: context.coordinator.hasRevealedWord && !navigating)
                }
            }
            uiView.highlightedRange = context.coordinator.highlightedRange
            uiView.highlightColor = highlightColor
            uiView.refreshHighlight()
        }

        private func scrollToRange(_ range: NSRange, reason: RevealReason, in textView: ReaderTextView, animated: Bool)
        {
            guard let manager = textView.textLayoutManager, let word = manager.textRange(for: range) else { return }
            manager.ensureLayoutThrough(word, reason: reason)
            guard let wordRect = manager.firstSegmentRect(for: word) else { return }
            let clampedY = textView.revealOffset(for: wordRect)
            guard animated else {
                textView.setContentOffset(CGPoint(x: 0, y: clampedY), animated: false)
                textView.correction = manager.settleReveal(of: word) { [weak textView] rect in
                    guard let textView, textView.window != nil, !textView.isDragging, !textView.isDecelerating else {
                        return false
                    }
                    defer { textView.refreshHighlight() }
                    let next = textView.revealOffset(for: rect)
                    guard abs(next - textView.contentOffset.y) > 0.5 else { return false }
                    textView.setContentOffset(CGPoint(x: 0, y: next), animated: false)
                    return true
                }
                return
            }
            UIView.animate(
                withDuration: 0.6, delay: 0, options: [.allowUserInteraction, .curveEaseOut],
                animations: {
                    textView.contentOffset = CGPoint(x: 0, y: clampedY)
                })
        }
        func makeCoordinator() -> Coordinator {
            Coordinator(self)
        }

        final class Coordinator: Renderer, UITextViewDelegate, UIGestureRecognizerDelegate {
            @objc func handleTap(_ gesture: UITapGestureRecognizer) {
                guard let textView = gesture.view as? UITextView else { return }

                if textView.selectedRange.length > 0 {
                    textView.selectedTextRange = nil
                    return
                }

                let point = gesture.location(in: textView)

                let adjustedPoint = CGPoint(
                    x: point.x - textView.textContainerInset.left,
                    y: point.y - textView.textContainerInset.top)
                // A note reference first: its label may have no word in it (`*`, `†`).
                if let offset = textView.textLayoutManager?.characterOffset(at: adjustedPoint),
                    parent.characterTapped(offset)
                {
                    lastUserInteraction = Date()
                    return
                }
                guard let range = textView.textLayoutManager?.wordRange(at: adjustedPoint) else { return }

                lastUserInteraction = Date()
                parent.wordTapped(range)
            }

            // Selection menu: add "Add to Notes" alongside the system actions (Copy, Look Up, Translate, …).
            func textView(
                _ textView: UITextView, editMenuForTextIn range: NSRange,
                suggestedActions: [UIMenuElement]
            ) -> UIMenu? {
                guard range.length > 0, self.parent.canAddNote(displayedRange: range) else { return nil }
                let addNote = UIAction(title: "Add to Notes", image: UIImage(systemName: "note.text.badge.plus")) {
                    [weak self, weak textView] _ in
                    guard let self, let textView else { return }
                    self.parent.addNote(displayedRange: range)
                    textView.selectedTextRange = nil
                }
                return UIMenu(children: Self.menuElements(suggestedActions, inserting: addNote))
            }

            private static let menuLog = Logger(subsystem: "com.koro.reader", category: "editMenu")

            /// Arranges the selection menu so Translate and "Add to Notes" both stay among
            /// the first visible quick actions. Inside the system lookup group the order
            /// becomes Translate, Add to Notes, Look Up, …; whatever groups the system puts
            /// before it (Copy, possibly Select All / Share) are left untouched.
            /// Fallbacks keep "Add to Notes" near the front rather than in the overflow:
            /// - no Translate in the lookup group → first item of the lookup group;
            /// - no lookup group → right after the standard edit group (Copy), else first.
            private static func menuElements(_ suggested: [UIMenuElement], inserting addNote: UIAction)
                -> [UIMenuElement]
            {
                var elements = suggested
                guard let lookupIndex = elements.firstIndex(where: { ($0 as? UIMenu)?.identifier == .lookup }),
                    let lookup = elements[lookupIndex] as? UIMenu
                else {
                    menuLog.debug("Edit menu has no lookup group; placing Add to Notes after standard edit actions")
                    let editIndex = elements.firstIndex(where: { ($0 as? UIMenu)?.identifier == .standardEdit })
                    elements.insert(addNote, at: editIndex.map { $0 + 1 } ?? 0)
                    return elements
                }

                var lookupChildren = lookup.children
                if let translateIndex = lookupChildren.firstIndex(where: { Self.isTranslate($0) }) {
                    let translate = lookupChildren.remove(at: translateIndex)
                    lookupChildren.insert(contentsOf: [translate, addNote], at: 0)
                } else {
                    menuLog.debug("Translate not found in lookup group; placing Add to Notes first in it")
                    lookupChildren.insert(addNote, at: 0)
                }
                elements[lookupIndex] = lookup.replacingChildren(lookupChildren)
                return elements
            }

            /// System Translate item. Its title is localized, so match on the command's
            /// selector (currently `_translate:`) or, if it's a UIAction, its identifier.
            private static func isTranslate(_ element: UIMenuElement) -> Bool {
                if let command = element as? UICommand {
                    return NSStringFromSelector(command.action).lowercased().contains("translate")
                }
                if let action = element as? UIAction {
                    return action.identifier.rawValue.lowercased().contains("translate")
                }
                return false
            }

            // Let the touch observer run alongside every other gesture (selection,
            // scrolling, tap-to-seek) so it never blocks them. Scoped to the observer only.
            func gestureRecognizer(
                _ gestureRecognizer: UIGestureRecognizer,
                shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
            ) -> Bool {
                gestureRecognizer is TouchObserverGestureRecognizer
                    || otherGestureRecognizer is TouchObserverGestureRecognizer
            }

            private var pendingShownReport: Task<Void, Never>?

            /// Any move of the visible area, the user's or ours: reports the shown place once it is still.
            func scrollViewDidScroll(_ scrollView: UIScrollView) {
                pendingShownReport?.cancel()
                pendingShownReport = Task { @MainActor [weak self, weak scrollView] in
                    try? await Task.sleep(for: .milliseconds(150))
                    guard !Task.isCancelled, let self, let textView = scrollView as? UITextView,
                        let offset = self.readingLineOffset(of: textView)
                    else { return }
                    self.parent.shownOffset(offset)
                }
            }

            // Detect manual scrolling
            func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
                lastUserInteraction = Date()
            }

            func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
                lastUserInteraction = Date()
                if !decelerate { reportVisibleOffset(of: scrollView) }
            }

            func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
                lastUserInteraction = Date()
                reportVisibleOffset(of: scrollView)
            }

            /// The text at the reveal line, a third of the way down: where `scrollToRange` puts a place.
            private func readingLineOffset(of textView: UITextView) -> Int? {
                let point = CGPoint(
                    x: textView.textContainerInset.left + 1,
                    y: textView.contentOffset.y + textView.bounds.height / 3 + 1)
                guard let position = textView.closestPosition(to: point) else { return nil }
                return textView.offset(from: textView.beginningOfDocument, to: position)
            }

            /// The place the user scrolled to.
            private func reportVisibleOffset(of scrollView: UIScrollView) {
                guard let textView = scrollView as? UITextView, let offset = readingLineOffset(of: textView) else {
                    return
                }
                parent.visibleOffset(offset)
                parent.onScrollStopped(isHighlightedWordVisible(in: textView))
            }

            /// Whether the highlighted word lies between the first and the last character that are on screen, not
            /// behind the bars. Nil without a highlighted word.
            private func isHighlightedWordVisible(in textView: UITextView) -> Bool? {
                guard let word = highlightedRange else { return nil }
                let inset = textView.adjustedContentInset
                let top = textView.contentOffset.y + inset.top
                let bottom = textView.contentOffset.y + textView.bounds.height - inset.bottom
                func offset(atY y: CGFloat, x: CGFloat? = nil) -> Int? {
                    let point = CGPoint(x: x ?? textView.textContainerInset.left + 1, y: y)
                    return textView.closestPosition(to: point).map {
                        textView.offset(from: textView.beginningOfDocument, to: $0)
                    }
                }
                // The end of the bottom line, not its start: a word in the middle of it is on screen.
                guard bottom > top, let first = offset(atY: top + 1),
                    let last = offset(atY: bottom - 1, x: textView.bounds.width)
                else { return nil }
                return TranscriptTextView.isVisible(word: word, first: first, last: last)
            }
        }
    }

    /// Observes whether any finger is on the view. Never recognizes, never delays or
    /// cancels touches, so UITextView's own selection/scroll gestures are unaffected.
    final class TouchObserverGestureRecognizer: UIGestureRecognizer {
        private let onChange: (Bool) -> Void
        private var activeTouches = 0

        init(onChange: @escaping (Bool) -> Void) {
            self.onChange = onChange
            super.init(target: nil, action: nil)
            cancelsTouchesInView = false
            delaysTouchesBegan = false
            delaysTouchesEnded = false
        }

        // Never let another recognizer (e.g. UITextView's selection/loupe gestures) force
        // us to fail mid-drag — we'd stop receiving touches and miss the finger lifting.
        override func canBePrevented(by preventingGestureRecognizer: UIGestureRecognizer) -> Bool {
            false
        }

        override func canPrevent(_ preventedGestureRecognizer: UIGestureRecognizer) -> Bool {
            false
        }

        override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
            super.touchesBegan(touches, with: event)
            if activeTouches == 0 { onChange(true) }
            activeTouches += touches.count
        }

        override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
            super.touchesEnded(touches, with: event)
            touchesFinished(touches)
        }

        override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
            super.touchesCancelled(touches, with: event)
            touchesFinished(touches)
        }

        private func touchesFinished(_ touches: Set<UITouch>) {
            activeTouches = max(0, activeTouches - touches.count)
            if activeTouches == 0 {
                onChange(false)
                state = .failed  // end this sequence so UIKit resets us
            }
        }

        override func reset() {
            super.reset()
            if activeTouches > 0 {
                activeTouches = 0
                onChange(false)
            }
        }
    }
#endif
