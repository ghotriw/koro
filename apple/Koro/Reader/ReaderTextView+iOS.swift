#if os(iOS)
    import SwiftUI
    import UniformTypeIdentifiers

    extension ReaderTextView: UIViewRepresentable {
        func makeCoordinator() -> Coordinator { Coordinator(self) }

        func makeUIView(context: Context) -> TextView {
            let view = TextView(usingTextLayoutManager: true)
            view.isEditable = false
            view.backgroundColor = .clear
            view.textContainerInset = UIEdgeInsets(top: 10, left: 20, bottom: 10, right: 20)
            // A tap on the status bar must not lose the place.
            view.scrollsToTop = false
            view.showsVerticalScrollIndicator = false
            view.contentInsetAdjustmentBehavior = .always
            view.delegate = context.coordinator
            view.textDragDelegate = context.coordinator
            // Links look as the text says.
            view.linkTextAttributes = [:]
            view.accessibilityElementsHidden = Self.isTested
            // The tests find the links of hidden text all the same, and would ask for the place of each.
            if Self.isTested { view.automationElements = [] }
            NotificationCenter.default.addObserver(
                context.coordinator, selector: #selector(Coordinator.leaves),
                name: UIApplication.willResignActiveNotification, object: nil)
            context.coordinator.view = view
            scroll.go = { [weak coordinator = context.coordinator] in coordinator?.go(to: $0) }
            scroll.stop = { [weak coordinator = context.coordinator] in coordinator?.stop() }
            // As with the bar of the system, the thumb is pressed for a moment first: a flick that begins there scrolls.
            let hold = UILongPressGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.holdsThumb))
            hold.minimumPressDuration = 0.15
            hold.delegate = context.coordinator
            view.addGestureRecognizer(hold)
            view.addGestureRecognizer(
                UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.tapped)))
            return view
        }

        func updateUIView(_ view: TextView, context: Context) {
            guard let target = update(view.textStorage, context.coordinator.state) else {
                context.coordinator.probe(view)
                return
            }
            view.pending = target
            view.setNeedsLayout()
        }

        final class TextView: UITextView {
            /// A place to show once the view has a size.
            var pending: NSRange?
            private var size = CGSize.zero
            /// The place stays where it was put for a moment: the bars still change what is free of the screen, and the
            /// animation of a rotation moves the text after its layout.
            private var held: (place: NSRange, until: ContinuousClock.Instant)?
            private(set) var isPlacing = false

            func letGo() { held = nil }

            override func copy(_ sender: Any?) {
                let text = ShownText.copied(selectedRange, of: textStorage)
                let rich = try? text.data(
                    from: NSRange(location: 0, length: text.length), documentAttributes: [.documentType: NSAttributedString.DocumentType.rtf])
                var item: [String: Any] = [UTType.utf8PlainText.identifier: text.string]
                item[UTType.rtf.identifier] = rich
                UIPasteboard.general.items = [item]
            }

            override func willMove(toWindow window: UIWindow?) {
                super.willMove(toWindow: window)
                if window == nil { (delegate as? Coordinator)?.reportIfMoving(self) }
            }

            override func layoutSubviews() {
                super.layoutSubviews()
                guard !isPlacing else { return }
                let coordinator = delegate as? Coordinator
                if bounds.size != size {
                    // The lines break elsewhere now: the same words come back to the reading line.
                    if bounds.width != size.width, size.width > 0, pending == nil {
                        coordinator?.keepPassing()
                        pending = coordinator?.state.target
                    }
                    size = bounds.size
                    coordinator?.showPlace()
                }
                guard window != nil, !bounds.isEmpty else { return }
                if let pending {
                    // A finger or a fling would go on from the old place.
                    isPlacing = true
                    if isTracking || isDragging || isDecelerating {
                        panGestureRecognizer.isEnabled = false
                        panGestureRecognizer.isEnabled = true
                        setContentOffset(contentOffset, animated: false)
                    }
                    isPlacing = false
                    held = (pending, .now + .seconds(1))
                    self.pending = nil
                }
                guard let held else { return }
                guard .now < held.until else { return letGo() }
                isPlacing = true
                coordinator?.show(held.place, in: self)
                isPlacing = false
            }
        }

        final class Coordinator: NSObject, UITextViewDelegate, UITextDragDelegate, UIGestureRecognizerDelegate {
            let state: State
            weak var view: TextView?
            init(_ parent: ReaderTextView) { state = State(parent) }

            /// The user leaves while the text still moves.
            func reportIfMoving(_ view: UIScrollView) { if view.isDragging || view.isDecelerating { report(view) } }

            func show(_ target: NSRange, in view: TextView) {
                guard let manager = view.textLayoutManager, let range = manager.textRange(target) else { return }
                approach(range, in: view, line: readingLine(of: view))
                // Also where nothing had to move.
                showPlace()
                probe(view)
            }

            private func approach(_ range: NSTextRange, in view: UITextView, line height: CGFloat) {
                guard let manager = view.textLayoutManager else { return }
                manager.approach(range) { y in
                    let insets = view.adjustedContentInset
                    var target = y + view.textContainerInset.top - insets.top - height
                    // Where the text ends is only known with the end on the screen.
                    if manager.showsEnd { target = min(target, view.contentSize.height - view.bounds.height + insets.bottom) }
                    target = max(-insets.top, target)
                    guard abs(target - view.contentOffset.y) > 0.5 else { return false }
                    view.setContentOffset(CGPoint(x: 0, y: target), animated: false)
                    view.layoutIfNeeded()
                    return true
                }
            }

            /// The user drags the scroll bar.
            func go(to share: Double) {
                guard let view, let range = view.textLayoutManager?.textRange(
                    NSRange(location: state.parent.scroll.offset(at: share), length: 1))
                else { return }
                view.letGo()
                approach(range, in: view, line: 0)
            }

            func stop() { if let view { report(view) } }

            /// The text still moved when its lines changed: what was at the reading line counts as read.
            func keepPassing() { if let passing = state.passing { state.read(passing) } }

            /// What the bars leave free, from the top left of the screen.
            private func area(_ view: UIView) -> CGRect {
                CGRect(origin: .zero, size: view.bounds.size).inset(by: view.safeAreaInsets)
            }

            private func isOnThumb(_ point: CGPoint) -> Bool {
                guard let view else { return false }
                let area = area(view)
                let inside = CGPoint(
                    x: point.x - view.bounds.minX - area.minX, y: point.y - view.bounds.minY - area.minY)
                return state.parent.scroll.isThumb(inside, in: area.size)
            }

            func gestureRecognizer(_ gesture: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
                isOnThumb(touch.location(in: view))
            }

            @objc func holdsThumb(_ gesture: UILongPressGestureRecognizer) {
                guard let view else { return }
                let scroll = state.parent.scroll
                let y = gesture.location(in: view).y - view.bounds.minY
                switch gesture.state {
                case .began: scroll.grab(at: y)
                case .changed: scroll.drag(to: y, in: area(view).height)
                default: scroll.release()
                }
            }

            func scrollViewDidScroll(_ scroll: UIScrollView) { showPlace() }

            /// On the scroll bar.
            func showPlace() {
                state.moved { [weak self] in
                    guard let self, let view, view.window != nil else { return nil }
                    let insets = view.adjustedContentInset
                    let top = view.contentOffset.y + insets.top - view.textContainerInset.top
                    let height = view.bounds.height - insets.top - insets.bottom
                    let isMoving = view.isDragging || view.isDecelerating
                    state.passing = isMoving ? view.textLayoutManager?.nearestOffset(to: linePoint(view)) : nil
                    return view.textLayoutManager?.offsets(from: top, to: top + height)
                }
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

            /// A link, by a tap, VoiceOver or a key.
            func textView(_ view: UITextView, primaryActionFor item: UITextItem, defaultAction: UIAction) -> UIAction? {
                guard case .link(let url) = item.content, let offset = ShownText.offset(of: url) else { return nil }
                return UIAction { [weak self] _ in self?.state.parent.onTap(offset) }
            }

            /// A long press on a link does not select: the menu has what the one of a selection has.
            func textView(
                _ view: UITextView, menuConfigurationFor item: UITextItem, defaultMenu: UIMenu
            ) -> UITextItem.MenuConfiguration? {
                guard case .link = item.content, let note = state.parent.noteRange(item.range) else { return nil }
                let text = (state.parent.text.source.text as NSString).substring(with: note)
                let copy = UIAction(title: "Copy", image: UIImage(systemName: "doc.on.doc")) { _ in Clipboard.copy(text) }
                return UITextItem.MenuConfiguration(preview: nil, menu: UIMenu(children: [copy, addition(of: note)]))
            }

            /// The system selects the link for its menu, and leaves it so: the next tap would only take the selection away.
            func textView(
                _ view: UITextView, textItemMenuWillEndFor item: UITextItem, animator: any UIContextMenuInteractionAnimating
            ) { view.selectedTextRange = nil }

            private func addition(of note: NSRange, then done: @escaping () -> Void = {}) -> UIAction {
                UIAction(title: "Add to Notes", image: UIImage(systemName: "note.text.badge.plus")) { [weak self] _ in
                    self?.state.parent.onAddNote(note)
                    done()
                }
            }

            func textDraggableView(
                _ draggable: UIView & UITextDraggable, itemsForDrag request: any UITextDragRequest
            ) -> [UIDragItem] {
                guard let view else { return [] }
                let start = view.offset(from: view.beginningOfDocument, to: request.dragRange.start)
                let length = view.offset(from: request.dragRange.start, to: request.dragRange.end)
                let text = ShownText.copied(NSRange(location: start, length: length), of: view.textStorage)
                return [UIDragItem(itemProvider: NSItemProvider(object: text))]
            }

            func scrollViewWillBeginDragging(_ scroll: UIScrollView) { view?.letGo() }

            func scrollViewDidEndDragging(_ view: UIScrollView, willDecelerate: Bool) {
                if !willDecelerate { report(view) }
            }

            func scrollViewDidEndDecelerating(_ view: UIScrollView) { report(view) }

            /// The reading line in the container.
            private func lineY(_ view: UITextView) -> CGFloat {
                view.contentOffset.y + view.adjustedContentInset.top + readingLine(of: view) - view.textContainerInset.top
            }

            private func linePoint(_ view: UITextView) -> CGPoint { CGPoint(x: 1, y: lineY(view) + 1) }

            func probe(_ view: UITextView) {
                state.parent.probe(view.textStorage, view.textLayoutManager) { self.lineY(view) }
            }

            private func report(_ scroll: UIScrollView) {
                guard let view = scroll as? TextView, !view.isPlacing else { return }
                probe(view)
                guard let offset = view.textLayoutManager?.nearestOffset(to: linePoint(view)) else { return }
                state.read(offset)
            }

            func textView(
                _ view: UITextView, editMenuForTextIn range: NSRange, suggestedActions: [UIMenuElement]
            ) -> UIMenu? {
                guard let note = state.parent.noteRange(range) else { return nil }
                let add = addition(of: note) { [weak view] in view?.selectedTextRange = nil }
                // Right after Copy.
                var actions = suggestedActions
                actions.insert(add, at: min(1, actions.count))
                return UIMenu(children: actions)
            }
        }
    }
#endif
