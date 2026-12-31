#if os(iOS)
    import SwiftUI
    import UniformTypeIdentifiers

    extension EnvironmentValues {
        @Entry var readerInsets: EdgeInsets?
    }

    extension ReaderTextView: UIViewRepresentable {
        func makeCoordinator() -> Coordinator { Coordinator(self) }

        func makeUIView(context: Context) -> TextView {
            let view = TextView(usingTextLayoutManager: true)
            view.isEditable = false
            view.backgroundColor = .clear
            view.registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (view: TextView, _) in
                view.showWord()
            }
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
            scroll.tell = { [weak view] in if let view { (view.delegate as? Coordinator)?.reportIfMoving(view) } }
            context.coordinator.state.reveal = { [weak coordinator = context.coordinator] in coordinator?.follow($0) }
            context.coordinator.state.isBusy = { [weak view] in
                guard let view else { return false }
                return view.isTracking || view.isDragging || view.isDecelerating || view.selectedRange.length > 0
            }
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
            view.readerInsets = context.environment.readerInsets
            let coordinator = context.coordinator
            let line = coordinator.state.isLaidOut ? coordinator.line(in: view) : nil
            let target = update(view.textStorage, coordinator.state)
            defer { view.showWord() }
            guard let target else {
                // Another note took some of the layout away.
                if let line, !coordinator.state.isLaidOut { view.placing { coordinator.settle(line, in: view) } }
                coordinator.probe(view)
                return
            }
            view.pending = target
            view.setNeedsLayout()
        }

        final class TextView: UITextView {
            /// A place to show once the view has a size, in the whole text.
            var pending: NSRange?
            var readerInsets: EdgeInsets? {
                didSet { if oldValue != readerInsets { setNeedsLayout() } }
            }
            private var size = CGSize.zero
            /// The place stays where it was put for a moment: the bars still change what is free of the screen, and the
            /// animation of a rotation moves the text after its layout.
            private var held: (place: NSRange, until: ContinuousClock.Instant)?
            private(set) var isPlacing = false

            func letGo() { held = nil }

            /// Behind the spoken word.
            private lazy var word: CAShapeLayer = {
                let shape = CAShapeLayer()
                layer.insertSublayer(shape, at: 0)
                return shape
            }()

            func showWord() {
                let origin = CGPoint(x: textContainerInset.left, y: textContainerInset.top)
                let state = (delegate as? Coordinator)?.state
                let stored = state?.storedWord
                let path = stored.flatMap { textLayoutManager?.background(of: $0, origin: origin) }
                let fill = (state?.parent.text.paint.spoken ?? KoroTheme.spoken).resolvedColor(with: traitCollection).cgColor
                guard path != word.path || word.fillColor != fill else { return }
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                word.fillColor = fill
                word.path = path
                CATransaction.commit()
            }

            /// Nothing but the user moves the text now: it was not just put somewhere, and has its size.
            var isSettled: Bool { pending == nil && bounds.size == size && held.map { .now >= $0.until } ?? true }

            /// Moves the text without a report of where it is, and without the place that is held.
            func placing(_ work: () -> Void) {
                isPlacing = true
                work()
                isPlacing = false
            }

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

            override func didMoveToWindow() {
                super.didMoveToWindow()
                // It may have been due while another screen was on top.
                if window != nil { (delegate as? Coordinator)?.renew(after: .milliseconds(100)) }
            }

            private var previousTopInset: CGFloat = 0

            override func layoutSubviews() {
                let atStart = contentOffset.y <= -previousTopInset + 0.5
                // UIKit may already account for part or all of each SwiftUI bar.
                if let readerInsets {
                    let top = max(0, readerInsets.top - (adjustedContentInset.top - contentInset.top))
                    let bottom = max(0, readerInsets.bottom - (adjustedContentInset.bottom - contentInset.bottom))
                    if abs(contentInset.top - top) > 0.5 { contentInset.top = top }
                    if abs(contentInset.bottom - bottom) > 0.5 { contentInset.bottom = bottom }
                }
                if let style = (delegate as? Coordinator)?.state.parent.text.style {
                    let margin = style.margin(width: bounds.width)
                    if textContainerInset.left != margin {
                        textContainerInset = UIEdgeInsets(top: 10, left: margin, bottom: 10, right: margin)
                    }
                }
                super.layoutSubviews()
                if previousTopInset != adjustedContentInset.top {
                    previousTopInset = adjustedContentInset.top
                    if atStart && !isTracking && !isDecelerating {
                        contentOffset.y = -previousTopInset
                    }
                }
                defer { showWord() }
                guard !isPlacing else { return }
                let coordinator = delegate as? Coordinator
                // All of the text in the view is laid out before a place in it is shown. Not in each step while an edge of
                // the window is dragged.
                var isOpened = pending != nil
                if bounds.size != size {
                    // The lines break elsewhere now: the same words come back to the reading line.
                    if bounds.width != size.width, size.width > 0, pending == nil {
                        coordinator?.keepPassing()
                        pending = coordinator?.state.target
                        isOpened = false
                    }
                    if bounds.width != size.width, size.width > 0 {
                        coordinator?.state.isLaidOut = false
                        coordinator?.renew(after: .milliseconds(500))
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
                placing {
                    if isOpened { coordinator?.layOut(self) }
                    coordinator?.show(held.place, in: self)
                }
            }
        }

        final class Coordinator: NSObject, UITextViewDelegate, UITextDragDelegate, UIGestureRecognizerDelegate {
            let state: State
            weak var view: TextView?
            private var renewing: Task<Void, Never>?
            /// The user scrolled without a finger, and it is not noted yet.
            private var hasScrolled = false
            /// The text goes along with the sound just now.
            private var isFollowing = false
            /// Those of the bars, and that they have just changed: the system moves the text along with them, before or after it
            /// says so.
            private var insets = UIEdgeInsets.zero
            private var insetsChange: Task<Void, Never>?
            init(_ parent: ReaderTextView) { state = State(parent) }

            /// The user leaves while the text still moves.
            func reportIfMoving(_ view: UIScrollView) { if isMoving(view) { report(view) } }

            private func isMoving(_ view: UIScrollView) -> Bool { view.isDragging || view.isDecelerating || hasScrolled }

            func show(_ target: NSRange, in view: TextView) {
                guard let range = state.window.stored(target).flatMap({ view.textLayoutManager?.textRange($0) }) else { return }
                approach(range, in: view, line: readingLine(of: view))
                hasScrolled = false
                // Also where nothing had to move.
                showPlace()
                probe(view)
            }

            /// Goes along with the sound.
            func follow(_ target: NSRange) {
                guard let view, view.window != nil, view.pending == nil, let manager = view.textLayoutManager else { return }
                view.letGo()
                isFollowing = false
                if state.window.stored(target) == nil { view.placing { state.fill(view.textStorage, around: target.location) } }
                guard let range = state.window.stored(target).flatMap({ manager.textRange($0) }) else { return }
                let isNear = manager.textViewportLayoutController.viewportRange?.intersects(range) == true
                guard isNear, state.isLaidOut, let line = manager.firstLine(of: range) else {
                    view.placing {
                        layOut(view)
                        show(target, in: view)
                    }
                    return
                }
                let place = CGPoint(x: 0, y: offset(view, y: line.minY, at: readingLine(of: view)))
                guard abs(place.y - view.contentOffset.y) > 0.5 else { return }
                isFollowing = true
                view.setContentOffset(place, animated: true)
            }

            func scrollViewDidEndScrollingAnimation(_ scroll: UIScrollView) {
                isFollowing = false
                renew(after: .milliseconds(100))
            }

            func layOut(_ view: UITextView) {
                guard !state.isLaidOut, let manager = view.textLayoutManager else { return }
                manager.ensureLayout(for: manager.documentRange)
                state.isLaidOut = true
            }

            /// Puts other text into the view when the user has come near the end of what is there. Only once the text rests
            /// and no finger is on it: it takes some frames, and a finger would go on from the old place.
            func renew(after delay: Duration) {
                renewing?.cancel()
                renewing = Task { [weak self] in
                    try? await Task.sleep(for: delay)
                    while !Task.isCancelled, let self, let view, view.window != nil {
                        let isMoving = view.isTracking || view.isDragging || view.isDecelerating || isFollowing
                        if !isMoving, view.pending == nil, state.parent.scroll.held == nil {
                            if hasScrolled { report(view) }
                            return renew(view)
                        }
                        try? await Task.sleep(for: .milliseconds(100))
                    }
                }
            }

            private func renew(_ view: TextView) {
                guard let line = line(in: view) else { return }
                // What is selected stays, and with it the text it is in.
                let isNear = state.window.holds(line.place, margin: (ReaderTextView.reach ?? 0) / 2) || view.selectedRange.length > 0
                guard !isNear || !state.isLaidOut else { return }
                view.placing {
                    if isNear {
                        // The lines broke elsewhere. To lay the text out again is not enough: TextKit goes on with the
                        // paragraphs it had at the old heights.
                        let selected = view.selectedRange
                        state.refill(view.textStorage)
                        if selected.length > 0 { view.selectedRange = selected }
                    } else {
                        state.fill(view.textStorage, around: line.place)
                    }
                    settle(line, in: view)
                }
            }

            /// What is at the reading line, in the whole text, and how far its line is from the top.
            func line(in view: UITextView) -> (place: Int, height: CGFloat)? {
                guard let manager = view.textLayoutManager, let offset = manager.nearestOffset(to: linePoint(view)),
                    let range = manager.textRange(NSRange(location: offset, length: 1)), let line = manager.firstLine(of: range)
                else { return nil }
                let top = view.contentOffset.y + view.adjustedContentInset.top - view.textContainerInset.top
                return (state.window.shown(offset), line.minY - top)
            }

            /// Lays out what is in the view, and brings a line back to where it was.
            func settle(_ line: (place: Int, height: CGFloat), in view: UITextView) {
                layOut(view)
                let stored = state.window.stored(NSRange(location: line.place, length: 1))
                guard let manager = view.textLayoutManager, let range = stored.flatMap(manager.textRange) else { return }
                approach(range, in: view, line: line.height)
            }

            private func approach(_ range: NSTextRange, in view: UITextView, line height: CGFloat) {
                guard let manager = view.textLayoutManager else { return }
                manager.approach(range, isLaidOut: state.isLaidOut) { y in
                    let target = offset(view, y: y, at: height)
                    guard abs(target - view.contentOffset.y) > 0.5 else { return false }
                    view.setContentOffset(CGPoint(x: 0, y: target), animated: false)
                    view.layoutIfNeeded()
                    return true
                }
            }

            /// Where the view is with a height of the text at one of the screen.
            private func offset(_ view: UITextView, y: CGFloat, at height: CGFloat) -> CGFloat {
                let insets = view.adjustedContentInset
                var target = y + view.textContainerInset.top - insets.top - height
                // Where the text ends is only known with the end on the screen.
                if view.textLayoutManager?.showsEnd == true {
                    target = min(target, view.contentSize.height - view.bounds.height + insets.bottom)
                }
                return max(-insets.top, target)
            }

            /// The user drags the scroll bar.
            func go(to share: Double) {
                guard let view else { return }
                state.touched()
                let place = state.parent.scroll.offset(at: share)
                // Little text for each step of the thumb; `stop` brings the rest.
                if !state.window.holds(place, margin: 5_000) { state.fill(view.textStorage, around: place, reach: 10_000) }
                let stored = state.window.stored(NSRange(location: place, length: 1))
                guard let range = stored.flatMap({ view.textLayoutManager?.textRange($0) }) else { return }
                view.letGo()
                view.placing { approach(range, in: view, line: 0) }
            }

            func stop() { if let view { rest(view) } }

            /// The user has stopped.
            private func rest(_ view: UIScrollView) {
                state.touched()
                report(view)
                renew(after: .milliseconds(100))
            }

            /// The text still moved when its lines changed: what was at the reading line counts as read.
            func keepPassing() { if let passing = state.passing { state.read(passing) } }

            /// What the bars leave free, from the top left of the screen.
            private func area(_ view: UIScrollView) -> CGRect {
                CGRect(origin: .zero, size: view.bounds.size).inset(by: view.adjustedContentInset)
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

            func scrollViewDidScroll(_ scroll: UIScrollView) {
                defer { showPlace() }
                guard let view, !view.isPlacing, !view.isDragging, !view.isDecelerating else { return }
                // A key or VoiceOver scrolls without a finger, and says nothing when it is done. To follow the bars is no
                // reading.
                if isFollowing { return }
                if view.isSettled, insetsChange == nil, view.adjustedContentInset == insets { hasScrolled = true }
                renew(after: .milliseconds(300))
            }

            func scrollViewDidChangeAdjustedContentInset(_ scroll: UIScrollView) {
                insets = scroll.adjustedContentInset
                showPlace()
                insetsChange?.cancel()
                insetsChange = Task { [weak self] in
                    await Task.yield()
                    if !Task.isCancelled { self?.insetsChange = nil }
                }
            }

            func textViewDidChangeSelection(_ textView: UITextView) {
                // The window waited for it.
                if let view, !view.isPlacing, view.selectedRange.length == 0 { renew(after: .milliseconds(100)) }
            }

            /// On the scroll bar.
            func showPlace() {
                state.moved { [weak self] in
                    guard let self, let view, view.window != nil else { return nil }
                    let insets = view.adjustedContentInset
                    let top = view.contentOffset.y + insets.top - view.textContainerInset.top
                    let height = view.bounds.height - insets.top - insets.bottom
                    state.passing = isMoving(view) ? offsetAtLine(view) : nil
                    guard let visible = view.textLayoutManager?.offsets(from: top, to: top + height) else { return nil }
                    return state.window.shown(visible.lowerBound)..<state.window.shown(visible.upperBound)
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
                state.touched()
                if view.selectedRange.length > 0 {
                    view.selectedTextRange = nil
                    return
                }
                let point = gesture.location(in: view)
                let inside = CGPoint(x: point.x - view.textContainerInset.left, y: point.y - view.textContainerInset.top)
                guard let offset = view.textLayoutManager?.character(at: inside) else { return }
                state.parent.onTap(state.parent.text.source(state.window.shown(offset)))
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
                guard case .link = item.content, let note = state.parent.noteRange(state.window.shown(item.range)) else { return nil }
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

            func scrollViewWillBeginDragging(_ scroll: UIScrollView) {
                isFollowing = false
                view?.letGo()
                state.touched()
            }

            func scrollViewDidEndDragging(_ view: UIScrollView, willDecelerate: Bool) {
                if !willDecelerate { rest(view) }
            }

            func scrollViewDidEndDecelerating(_ view: UIScrollView) { rest(view) }

            /// The reading line in the container.
            private func lineY(_ view: UITextView) -> CGFloat {
                view.contentOffset.y + view.adjustedContentInset.top + readingLine(of: view) - view.textContainerInset.top
            }

            private func linePoint(_ view: UITextView) -> CGPoint { CGPoint(x: 1, y: lineY(view) + 1) }

            private func offsetAtLine(_ view: UITextView) -> Int? {
                view.textLayoutManager?.nearestOffset(to: linePoint(view)).map(state.window.shown)
            }

            func probe(_ view: UITextView) {
                state.parent.probe(view.textStorage, view.textLayoutManager, in: state.window) { self.lineY(view) }
            }

            private func report(_ scroll: UIScrollView) {
                guard let view = scroll as? TextView, !view.isPlacing else { return }
                hasScrolled = false
                probe(view)
                guard let offset = offsetAtLine(view) else { return }
                state.read(offset)
            }

            func textView(
                _ view: UITextView, editMenuForTextIn range: NSRange, suggestedActions: [UIMenuElement]
            ) -> UIMenu? {
                guard let note = state.parent.noteRange(state.window.shown(range)) else { return nil }
                let add = addition(of: note) { [weak view] in view?.selectedTextRange = nil }
                // Right after Copy.
                var actions = suggestedActions
                actions.insert(add, at: min(1, actions.count))
                return UIMenu(children: actions)
            }
        }
    }
#endif
