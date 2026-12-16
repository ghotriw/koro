#if os(iOS)
    import SwiftUI
    import os

    // SwiftUI can supply the restored word before the first usable layout.
    final class ReaderTextView: UITextView {
        var pendingReveal: (() -> Void)?

        override func layoutSubviews() {
            super.layoutSubviews()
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

            // Bottom inset = room for the player controls overlaid at the bottom.
            // Keep it small: UIKit treats the inset as covered area, and selection
            // auto-scroll kicks in as soon as the finger reaches it (a 400pt inset made
            // that happen from the middle of the screen).
            textView.contentInset = UIEdgeInsets(top: 0, left: 0, bottom: 80, right: 0)
            textView.textContainerInset = UIEdgeInsets(top: 10, left: 20, bottom: 0, right: 20)

            textView.delegate = context.coordinator

            let tapGesture = UITapGestureRecognizer(
                target: context.coordinator, action: #selector(Coordinator.handleTap(_:)))
            textView.addGestureRecognizer(tapGesture)

            // Passive observer: reports finger down/up without affecting other gestures.
            let touchObserver = TouchObserverGestureRecognizer { [weak coordinator = context.coordinator] isDown in
                guard let coordinator else { return }
                coordinator.isInteracting = isDown
                coordinator.lastUserInteraction = Date()
            }
            touchObserver.delegate = context.coordinator
            textView.addGestureRecognizer(touchObserver)

            return textView
        }

        func updateUIView(_ uiView: ReaderTextView, context: Context) {
            let initialLayout = !context.coordinator.hasRendered || context.coordinator.parent.text != text
            if initialLayout || context.coordinator.parent.activeRange != activeRange {
                uiView.pendingReveal = nil
            }
            render(
                in: uiView.textStorage,
                coordinator: context.coordinator,
                allowsPlaybackFollowing: uiView.selectedRange.length == 0 && !uiView.isDragging
                    && !uiView.isDecelerating
            ) { range in
                if initialLayout || uiView.window == nil || uiView.bounds.isEmpty || uiView.contentSize.height <= 0 {
                    uiView.pendingReveal = { [weak uiView] in
                        guard let uiView else { return }
                        scrollToRange(range, in: uiView, animated: false)
                    }
                    uiView.setNeedsLayout()
                } else {
                    uiView.pendingReveal = nil
                    scrollToRange(range, in: uiView, animated: true)
                }
            }
        }

        private func scrollToRange(_ range: NSRange, in textView: UITextView, animated: Bool) {
            guard let layoutManager = textView.textLayoutManager,
                let textContentManager = layoutManager.textContentManager
            else { return }

            guard
                let start = textContentManager.location(
                    textContentManager.documentRange.location, offsetBy: range.location),
                let end = textContentManager.location(start, offsetBy: range.length),
                let textRange = NSTextRange(location: start, end: end)
            else { return }

            // CRITICAL FIX: Ensure layout is computed from the beginning to the current word.
            // TextKit 2 uses estimated heights for fragments that haven't been laid out yet.
            // Custom lineSpacing (lineHeightMultiple) often causes these estimates to be wrong,
            // leading to accumulated drift as we move further into a large text.
            if let headRange = NSTextRange(location: textContentManager.documentRange.location, end: end) {
                layoutManager.ensureLayout(for: headRange)
            }

            var wordRect = CGRect.null

            // Find the precise rect of the word segment
            layoutManager.enumerateTextSegments(in: textRange, type: .standard, options: []) { range, rect, _, _ in
                wordRect = rect
                return false  // We just need the first segment of the word
            }

            guard !wordRect.isNull else { return }

            // Calculate target offset:
            // wordRect.origin.y is relative to the text layout
            // We add textContainerInset.top because contentOffset starts from the top of the view
            let wordYInTextView = wordRect.origin.y + textView.textContainerInset.top
            let targetY = wordYInTextView - (textView.bounds.height / 3.0)

            // Clamp the scroll to prevent bounce-back issues at the very top.
            // We use adjustedContentInset because contentInsetAdjustmentBehavior is .always,
            // which accounts for the safe area (navigation bar, etc.)
            let minOffset = -textView.adjustedContentInset.top
            let maxOffset = textView.contentSize.height - textView.bounds.height + textView.adjustedContentInset.bottom
            let clampedY = max(minOffset, min(targetY, maxOffset))

            guard animated else {
                textView.setContentOffset(CGPoint(x: 0, y: clampedY), animated: false)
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

                // Final Pure TextKit 2 hit-testing implementation
                guard let layoutManager = textView.textLayoutManager,
                    let textContentManager = layoutManager.textContentManager
                else { return }

                // 1. Adjust point for container insets
                let adjustedPoint = CGPoint(
                    x: point.x - textView.textContainerInset.left,
                    y: point.y - textView.textContainerInset.top)

                // 2. Use the documented TextKit 2 API for semantic word selection
                let navigation = layoutManager.textSelectionNavigation
                guard
                    let selection = navigation.textSelection(
                        for: .word,
                        enclosing: adjustedPoint,
                        inContainerAt: textContentManager.documentRange.location),
                    let textRange = selection.textRanges.first
                else {
                    return
                }

                // 3. Convert NSTextRange to NSRange
                let startOffset = textContentManager.offset(
                    from: textContentManager.documentRange.location, to: textRange.location)
                let endOffset = textContentManager.offset(
                    from: textContentManager.documentRange.location, to: textRange.endLocation)
                let nsRange = NSRange(location: startOffset, length: endOffset - startOffset)

                lastUserInteraction = Date()
                parent.onWordTapped(nsRange)
            }

            // Selection menu: add "Add to Notes" alongside the system actions (Copy, Look Up, Translate, …).
            func textView(
                _ textView: UITextView, editMenuForTextIn range: NSRange,
                suggestedActions: [UIMenuElement]
            ) -> UIMenu? {
                guard range.length > 0 else { return nil }
                let addNote = UIAction(title: "Add to Notes", image: UIImage(systemName: "note.text.badge.plus")) {
                    [weak self, weak textView] _ in
                    guard let self, let textView else { return }
                    self.parent.addNote(in: textView.textStorage.string as NSString, range: range)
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

            // Detect manual scrolling
            func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
                lastUserInteraction = Date()
            }

            func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
                lastUserInteraction = Date()
            }

            func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
                lastUserInteraction = Date()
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
