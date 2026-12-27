#if os(iOS)
    import SwiftUI

    extension ReaderTextView: UIViewRepresentable {
        func makeCoordinator() -> Coordinator { Coordinator(self) }

        func makeUIView(context: Context) -> TextView {
            let view = TextView(usingTextLayoutManager: true)
            view.isEditable = false
            view.backgroundColor = .clear
            view.textContainerInset = UIEdgeInsets(top: 10, left: 20, bottom: 10, right: 20)
            // A tap on the status bar must not lose the place.
            view.scrollsToTop = false
            view.contentInsetAdjustmentBehavior = .always
            view.delegate = context.coordinator
            view.accessibilityElementsHidden = Self.isTested
            NotificationCenter.default.addObserver(
                context.coordinator, selector: #selector(Coordinator.leaves),
                name: UIApplication.willResignActiveNotification, object: nil)
            context.coordinator.view = view
            view.addGestureRecognizer(
                UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.tapped)))
            return view
        }

        func updateUIView(_ view: TextView, context: Context) {
            guard let target = update(view.textStorage, context.coordinator.state) else {
                context.coordinator.probe(view)
                return
            }
            context.coordinator.state.correction?.cancel()
            view.pending = target
            view.setNeedsLayout()
        }

        final class TextView: UITextView {
            /// A place to show once the view has a size.
            var pending: NSRange?
            private var width: CGFloat = 0

            override func willMove(toWindow window: UIWindow?) {
                super.willMove(toWindow: window)
                if window == nil { (delegate as? Coordinator)?.reportIfMoving(self) }
            }

            override func layoutSubviews() {
                super.layoutSubviews()
                if bounds.width != width {
                    // The lines break elsewhere now: the same words come back to the reading line.
                    if width > 0, pending == nil { pending = (delegate as? Coordinator)?.state.target }
                    width = bounds.width
                }
                guard let target = pending, window != nil, !bounds.isEmpty else { return }
                pending = nil
                (delegate as? Coordinator)?.show(target, in: self)
            }
        }

        final class Coordinator: NSObject, UITextViewDelegate {
            let state: State
            weak var view: TextView?
            init(_ parent: ReaderTextView) { state = State(parent) }

            /// The user leaves while the text still moves.
            func reportIfMoving(_ view: UIScrollView) { if view.isDragging || view.isDecelerating { report(view) } }

            func show(_ target: NSRange, in view: TextView) {
                guard let manager = view.textLayoutManager, let range = manager.textRange(target),
                    let line = manager.lineAfterLayout(of: range)
                else { return }
                scroll(view, to: line)
                probe(view)
                state.correction = settle { [weak view] in
                    guard let view, view.window != nil, !view.isTracking, !view.isDecelerating else { return false }
                    manager.textViewportLayoutController.layoutViewport()
                    guard let line = manager.firstLine(of: range) else { return false }
                    defer { self.probe(view) }
                    return self.scroll(view, to: line)
                }
            }

            /// Says whether the view moved.
            @discardableResult
            private func scroll(_ view: UITextView, to line: CGRect) -> Bool {
                let insets = view.adjustedContentInset
                let target = line.minY + view.textContainerInset.top - insets.top - readingLine(of: view)
                let end = view.contentSize.height - view.bounds.height + insets.bottom
                let y = max(-insets.top, min(target, end))
                guard abs(y - view.contentOffset.y) > 0.5 else { return false }
                view.setContentOffset(CGPoint(x: 0, y: y), animated: false)
                return true
            }

            /// From the top of what the bars leave free.
            private func readingLine(of view: UIScrollView) -> CGFloat {
                let insets = view.adjustedContentInset
                return max(0, view.bounds.height - insets.top - insets.bottom) * ReaderTextView.line
            }

            @objc func leaves() { if let view { reportIfMoving(view) } }

            @objc func tapped(_ gesture: UITapGestureRecognizer) {
                guard let view = gesture.view as? UITextView else { return }
                if view.selectedRange.length > 0 {
                    view.selectedTextRange = nil
                    return
                }
                let point = gesture.location(in: view)
                let inside = CGPoint(x: point.x - view.textContainerInset.left, y: point.y - view.textContainerInset.top)
                guard let offset = view.textLayoutManager?.character(at: inside) else { return }
                state.parent.onTap(state.parent.text.source(offset))
            }

            func scrollViewWillBeginDragging(_ view: UIScrollView) { state.correction?.cancel() }

            func scrollViewDidEndDragging(_ view: UIScrollView, willDecelerate: Bool) {
                if !willDecelerate { report(view) }
            }

            func scrollViewDidEndDecelerating(_ view: UIScrollView) { report(view) }

            /// The reading line in the container.
            private func lineY(_ view: UITextView) -> CGFloat {
                view.contentOffset.y + view.adjustedContentInset.top + readingLine(of: view) - view.textContainerInset.top
            }

            func probe(_ view: UITextView) {
                state.parent.probe(view.textStorage, view.textLayoutManager) { self.lineY(view) }
            }

            private func report(_ scroll: UIScrollView) {
                guard let view = scroll as? UITextView else { return }
                probe(view)
                let point = CGPoint(x: 1, y: lineY(view) + 1)
                guard let offset = view.textLayoutManager?.nearestOffset(to: point) else { return }
                state.read(offset)
            }

            func textView(
                _ view: UITextView, editMenuForTextIn range: NSRange, suggestedActions: [UIMenuElement]
            ) -> UIMenu? {
                guard let note = state.parent.noteRange(range) else { return nil }
                let add = UIAction(title: "Add to Notes", image: UIImage(systemName: "note.text.badge.plus")) {
                    [weak self, weak view] _ in
                    self?.state.parent.onAddNote(note)
                    view?.selectedTextRange = nil
                }
                // Right after Copy.
                var actions = suggestedActions
                actions.insert(add, at: min(1, actions.count))
                return UIMenu(children: actions)
            }
        }
    }
#endif
