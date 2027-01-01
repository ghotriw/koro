#if os(macOS)
    import SwiftUI

    extension ReaderTextView {
        func withPlayer<Bar: View>(bannerHeight: CGFloat, @ViewBuilder _ bar: () -> Bar) -> some View {
            Controller(reader: self, bar: bar(), bannerHeight: bannerHeight)
        }

        // AppKit tracks the scroll edge when the scroll view is the item's content view.
        private struct Controller<Bar: View>: NSViewControllerRepresentable {
            let reader: ReaderTextView
            let bar: Bar
            let bannerHeight: CGFloat

            func makeCoordinator() -> ReaderTextView.State { ReaderTextView.State(reader) }

            func makeNSViewController(context: Context) -> NSSplitViewController {
                let controller = NSSplitViewController()
                let page = NSViewController()
                page.view = reader.makeScrollView(context.coordinator)
                let item = NSSplitViewItem(viewController: page)
                item.automaticallyAdjustsSafeAreaInsets = true
                controller.addSplitViewItem(item)
                let accessory = NSSplitViewItemAccessoryViewController()
                accessory.automaticallyAppliesContentInsets = false
                accessory.view = NSHostingView(rootView: bar)
                item.bottomAlignedAccessoryViewControllers = [accessory]
                return controller
            }

            func updateNSViewController(_ controller: NSSplitViewController, context: Context) {
                guard let item = controller.splitViewItems.first,
                    let scroll = item.viewController.view as? ReaderTextView.ScrollView
                else { return }
                let host = item.bottomAlignedAccessoryViewControllers.first?.view as? NSHostingView<Bar>
                host?.rootView = bar
                scroll.bannerHeight = bannerHeight
                reader.updateScrollView(scroll, context.coordinator)
            }
        }

        private func makeScrollView(_ state: State) -> ScrollView {
            let view = TextView(usingTextLayoutManager: true)
            view.state = state
            view.isEditable = false
            view.isSelectable = true
            view.drawsBackground = false
            // Links look as the text says.
            view.linkTextAttributes = [.cursor: NSCursor.pointingHand]
            view.textContainerInset = NSSize(width: 20, height: TextView.margin)
            view.isVerticallyResizable = true
            view.autoresizingMask = [.width]
            view.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude)
            view.textContainer?.widthTracksTextView = true
            let scroll = ScrollView()
            self.scroll.go = { [weak scroll] in scroll?.go(to: $0) }
            self.scroll.stop = { [weak view] in view?.scrollBarStopped() }
            self.scroll.tell = { [weak view] in view?.tellPlace() }
            state.reveal = { [weak scroll] in scroll?.follow($0) }
            state.isBusy = { [weak view] in view?.isBusy ?? false }
            scroll.drawsBackground = false
            scroll.documentView = view
            return scroll
        }

        private func updateScrollView(_ scroll: ScrollView, _ state: State) {
            guard let view = scroll.documentView as? TextView, let storage = view.textStorage else { return }
            let target = update(storage, state)
            view.showWord()
            guard let target else { return }
            scroll.stopFollowing()
            state.correction?.cancel()
            scroll.pending = target
            scroll.needsLayout = true
        }

        final class ScrollView: NSScrollView {
            /// A place to show once the view has a size.
            var pending: NSRange?
            /// The notice above the player. Not an inset: the system draws the background of the player behind all of that.
            var bannerHeight: CGFloat = 0 {
                didSet { if bannerHeight != oldValue { needsLayout = true } }
            }
            private var width: CGFloat = 0
            private var visible = CGSize.zero

            override func viewDidMoveToWindow() {
                super.viewDidMoveToWindow()
                if pending != nil { needsLayout = true }
            }

            /// The lines break elsewhere now: the same words come back to the reading line.
            private func keepPlace() {
                guard let view = documentView as? TextView, view.bounds.width != width else { return }
                if width > 0, pending == nil { pending = view.state?.target }
                width = view.bounds.width
            }

            override func viewDidEndLiveResize() {
                super.viewDidEndLiveResize()
                needsLayout = true
            }

            override func layout() {
                super.layout()
                // A taller player changes the inset without resizing the clip view.
                let size = CGSize(width: contentView.bounds.width, height: visibleHeight)
                if size != visible {
                    visible = size
                    (documentView as? TextView)?.showPlace()
                }
                (documentView as? TextView)?.room = bannerHeight
                // Once, and not for every step while the user drags the edge.
                if !inLiveResize {
                    keepPlace()
                    if let view = documentView as? TextView, let style = view.state?.parent.text.style {
                        let margin = style.margin(width: view.bounds.width)
                        if view.textContainerInset.width != margin {
                            view.textContainerInset.width = margin
                        }
                    }
                }
                guard let target = pending, window != nil, !contentView.bounds.isEmpty,
                    let view = documentView as? TextView, view.bounds.width > 0
                else { return }
                pending = nil
                show(target, in: view)
            }

            private func show(_ target: NSRange, in view: TextView) {
                guard let manager = view.textLayoutManager, let range = manager.textRange(target) else { return }
                approach(range, in: view, line: readingLine)
                // Also where nothing had to move.
                view.showPlace()
                view.state?.correction = settle { [weak self, weak view] in
                    guard let self, let view, view.window != nil else { return false }
                    manager.textViewportLayoutController.layoutViewport()
                    guard let line = manager.firstLine(of: range) else { return false }
                    return scroll(view, to: line.minY, at: readingLine)
                }
            }

            /// Goes along with the sound.
            func follow(_ target: NSRange) {
                guard window != nil, pending == nil, let view = documentView as? TextView,
                    let manager = view.textLayoutManager, let range = manager.textRange(target)
                else { return }
                view.state?.correction?.cancel()
                guard manager.textViewportLayoutController.viewportRange?.intersects(range) == true,
                    let line = manager.firstLine(of: range)
                else {
                    stopFollowing()
                    return show(target, in: view)
                }
                let origin = origin(view, y: line.minY, at: readingLine)
                guard abs(origin.y - contentView.bounds.minY) > 0.5 else { return }
                NSAnimationContext.runAnimationGroup {
                    $0.duration = 0.3
                    contentView.animator().setBoundsOrigin(origin)
                }
                reflectScrolledClipView(contentView)
            }

            /// The user or a jump takes over from the animation.
            func stopFollowing() {
                NSAnimationContext.runAnimationGroup {
                    $0.duration = 0
                    contentView.animator().setBoundsOrigin(contentView.bounds.origin)
                }
            }

            private func approach(_ range: NSTextRange, in view: TextView, line height: CGFloat) {
                view.textLayoutManager?.approach(range) {
                    // AppKit makes the view as high as the text only here.
                    view.layoutSubtreeIfNeeded()
                    guard scroll(view, to: $0, at: height) else { return false }
                    view.layoutSubtreeIfNeeded()
                    return true
                }
            }

            /// Where the view is with a height of the text at one of the screen.
            private func origin(_ view: NSTextView, y: CGFloat, at height: CGFloat) -> CGPoint {
                var bounds = contentView.bounds
                bounds.origin.y = view.textContainerOrigin.y + y - contentInsets.top - height
                return contentView.constrainBoundsRect(bounds).origin
            }

            /// Says whether the view moved.
            @discardableResult
            private func scroll(_ view: NSTextView, to y: CGFloat, at height: CGFloat) -> Bool {
                let target = origin(view, y: y, at: height)
                guard abs(target.y - contentView.bounds.minY) > 0.5 else { return false }
                view.scroll(target)
                return true
            }

            /// The user drags the scroll bar.
            func go(to share: Double) {
                guard let view = documentView as? TextView, let state = view.state,
                    let range = view.textLayoutManager?.textRange(
                        NSRange(location: state.parent.scroll.offset(at: share), length: 1))
                else { return }
                state.correction?.cancel()
                stopFollowing()
                state.touched()
                approach(range, in: view, line: 0)
            }

            var visibleHeight: CGFloat {
                max(0, contentView.bounds.height - contentInsets.top - contentInsets.bottom - bannerHeight)
            }

            /// From the top of what the bars leave free.
            var readingLine: CGFloat {
                visibleHeight * ReaderTextView.line
            }
        }

        final class TextView: NSTextView {
            static let margin: CGFloat = 12
            var state: State?
            /// Below the text, to scroll its last line above the notice.
            var room: CGFloat = 0 {
                didSet { if room != oldValue { textContainerInset.height = Self.margin + room / 2 } }
            }

            /// The inset is the same above and below, but the room is only below.
            override var textContainerOrigin: NSPoint {
                NSPoint(x: super.textContainerOrigin.x, y: Self.margin)
            }

            private var click: Task<Void, Never>?
            private var report: Task<Void, Never>?
            /// Where the view was before the user began to scroll: a key can scroll nothing.
            private var baseline: CGFloat?
            /// The text still moves by itself.
            private var isLive = false
            /// Behind the spoken word.
            private var word: CGPath?

            func showWord() {
                let now = state?.storedWord.flatMap { textLayoutManager?.background(of: $0, origin: textContainerOrigin) }
                guard now != word else { return }
                for path in [word, now] { if let path { setNeedsDisplay(path.boundingBoxOfPath) } }
                word = now
            }

            override func draw(_ dirty: NSRect) {
                if let word, let context = NSGraphicsContext.current?.cgContext {
                    context.saveGState()
                    context.setFillColor((state?.parent.text.paint.spoken ?? KoroTheme.spoken).cgColor)
                    context.addPath(word)
                    context.fillPath()
                    context.restoreGState()
                }
                super.draw(dirty)
            }

            var isBusy: Bool { isLive || holdsThumb || selectedRange().length > 0 }

            /// Text above the screen is laid out as it comes, and proves higher or lower than guessed. AppKit moves the view
            /// along, but not when the difference is larger than the screen: then the text would jump by it.
            override func layout() {
                layoutText()
                showWord()
            }

            private func layoutText() {
                guard let manager = textLayoutManager, let clip = enclosingScrollView?.contentView,
                    let anchor = manager.textViewportLayoutController.viewportRange?.location,
                    manager.documentRange.contains(anchor) || anchor.isEqual(manager.documentRange.location),
                    let before = manager.firstLine(of: NSTextRange(location: anchor))?.minY,
                    // Otherwise the view was sent elsewhere.
                    abs(before - clip.bounds.minY) < 4 * clip.bounds.height
                else { return super.layout() }
                let start = clip.bounds.minY
                super.layout()
                for _ in 0..<4 {
                    guard let now = manager.firstLine(of: NSTextRange(location: anchor))?.minY else { return }
                    let missing = (now - before) - (clip.bounds.minY - start)
                    guard abs(missing) > 0.5 else { return }
                    scroll(NSPoint(x: 0, y: clip.bounds.minY + missing))
                    super.layout()
                }
            }

            override func pageDown(_ sender: Any?) { turnPage(1) }
            override func pageUp(_ sender: Any?) { turnPage(-1) }
            override func scrollPageDown(_ sender: Any?) { turnPage(1) }
            override func scrollPageUp(_ sender: Any?) { turnPage(-1) }

            /// For AppKit a page is as high as the whole view, whatever covers it and whatever `verticalPageScroll` says: the
            /// lines behind the player would be passed over.
            private func turnPage(_ direction: CGFloat) {
                guard let scroll = enclosingScrollView as? ScrollView else { return }
                var bounds = scroll.contentView.bounds
                bounds.origin.y += direction * max(0, scroll.visibleHeight - 20)
                self.scroll(scroll.contentView.constrainBoundsRect(bounds).origin)
            }

            override func scrollWheel(with event: NSEvent) {
                userScrolls()
                super.scrollWheel(with: event)
            }

            override func keyDown(with event: NSEvent) {
                if event.modifierFlags.isDisjoint(with: [.command, .option, .control]) {
                    switch event.specialKey {
                    case .tab?: if selectLink(forward: true) { return }
                    case .backTab?: if selectLink(forward: false) { return }
                    case .carriageReturn?, .enter?: if followSelectedLink() { return }
                    default: break
                    }
                }
                userScrolls()
                super.keyDown(with: event)
            }

            override func viewWillMove(toWindow window: NSWindow?) {
                super.viewWillMove(toWindow: window)
                if window == nil, baseline != nil {
                    // The user leaves right after scrolling.
                    report?.cancel()
                    isLive = false
                    reportPlace()
                }
                NotificationCenter.default.removeObserver(self, name: NSView.boundsDidChangeNotification, object: nil)
                let scrolling = [NSScrollView.willStartLiveScrollNotification, NSScrollView.didEndLiveScrollNotification]
                for name in scrolling { NotificationCenter.default.removeObserver(self, name: name, object: nil) }
                guard window != nil, let scroll = enclosingScrollView else { return }
                scroll.contentView.postsBoundsChangedNotifications = true
                NotificationCenter.default.addObserver(
                    self, selector: #selector(moved), name: NSView.boundsDidChangeNotification, object: scroll.contentView)
                for name in scrolling {
                    NotificationCenter.default.addObserver(self, selector: #selector(liveScroll), name: name, object: scroll)
                }
            }

            @objc private func liveScroll(_ notification: Notification) {
                isLive = notification.name == NSScrollView.willStartLiveScrollNotification
                userScrolls()
            }

            private func userScrolls() {
                click?.cancel()
                (enclosingScrollView as? ScrollView)?.stopFollowing()
                state?.touched()
                state?.correction?.cancel()
                if baseline == nil { baseline = enclosingScrollView?.contentView.bounds.minY }
                scheduleReport()
            }

            @objc private func moved() {
                if baseline != nil { scheduleReport() }
                showPlace()
            }

            /// On the scroll bar.
            func showPlace() {
                state?.moved { [weak self] in self?.visible }
            }

            /// The characters on the screen.
            private var visible: Range<Int>? {
                guard let scroll = enclosingScrollView as? ScrollView else { return nil }
                let top = scroll.contentView.bounds.minY + scroll.contentInsets.top - textContainerOrigin.y
                let height = scroll.visibleHeight
                return textLayoutManager?.offsets(from: top, to: top + height)
            }

            func scrollBarStopped() {
                // Any place it was left at counts.
                baseline = -.infinity
                reportPlace()
            }

            /// Once the view has been still for a moment: the wheel and the keys do not say when they are done.
            private func scheduleReport() {
                report?.cancel()
                report = Task { [weak self] in
                    try? await Task.sleep(for: .milliseconds(200))
                    if !Task.isCancelled { self?.reportPlace() }
                }
            }

            /// Before a button of the player: Play starts at the place that is shown.
            func tellPlace() {
                guard baseline != nil else { return }
                report?.cancel()
                reportPlace(isStill: false)
            }

            private func reportPlace(isStill: Bool = true) {
                guard !isLive || !isStill, let state, let scroll = enclosingScrollView as? ScrollView else { return }
                let y = scroll.contentView.bounds.minY
                defer { baseline = nil }
                guard y != baseline else { return }
                let line = y + scroll.contentInsets.top + scroll.readingLine
                let point = CGPoint(x: 1, y: line - textContainerOrigin.y + 1)
                guard let offset = textLayoutManager?.nearestOffset(to: point) else { return }
                state.read(offset)
            }

            /// Copied or dragged.
            override var writablePasteboardTypes: [NSPasteboard.PasteboardType] { [.rtf, .string] }

            override func writeSelection(to board: NSPasteboard, type: NSPasteboard.PasteboardType) -> Bool {
                guard type == .rtf, let storage = textStorage else { return super.writeSelection(to: board, type: type) }
                let text = ShownText.copied(selectedRange(), of: storage)
                let data = text.rtf(from: NSRange(location: 0, length: text.length))
                return data.map { board.setData($0, forType: .rtf) } ?? false
            }

            private var holdsThumb = false

            /// A link, by a click, VoiceOver or a key.
            override func clicked(onLink link: Any, at index: Int) {
                click?.cancel()
                isLink = true
                if let offset = ShownText.offset(of: link) { state?.parent.onTap(offset) }
            }

            /// The click that is handled now was on a link.
            private var isLink = false

            /// The system has no key for the links of a text. Tab selects the next one on the screen, and Return follows it. After
            /// the last one Tab leaves the text, as ever: it does not scroll, so the place stays.
            private func selectLink(forward: Bool) -> Bool {
                guard let visible, let storage = textStorage else { return false }
                var links: [NSRange] = []
                let screen = NSRange(visible).intersection(NSRange(location: 0, length: storage.length)) ?? NSRange()
                storage.enumerateAttribute(.link, in: screen) { link, range, _ in if link != nil { links.append(range) } }
                let selected = selectedRange()
                let isHere = selected.length > 0 && selected.intersection(screen)?.length ?? 0 > 0
                let next =
                    if !isHere { forward ? links.first : links.last }
                    else if forward { links.first { $0.location >= NSMaxRange(selected) } }
                    else { links.last { NSMaxRange($0) <= selected.location } }
                guard let next else { return false }
                setSelectedRange(next)
                return true
            }

            private func followSelectedLink() -> Bool {
                let selected = selectedRange()
                var range = NSRange()
                guard selected.length > 0,
                    let link = textStorage?.attribute(.link, at: selected.location, longestEffectiveRange: &range, in: selected),
                    range == selected
                else { return false }
                setSelectedRange(NSRange(location: selected.location, length: 0))
                clicked(onLink: link, at: selected.location)
                return true
            }

            /// Where an event is in what the bars leave free, from the top left, and the size of that.
            private func screen(_ event: NSEvent) -> (CGPoint, CGSize)? {
                guard let scroll = enclosingScrollView as? ScrollView else { return nil }
                let (clip, insets) = (scroll.contentView, scroll.contentInsets)
                let point = clip.convert(event.locationInWindow, from: nil)
                let height = scroll.visibleHeight
                return (
                    CGPoint(x: point.x - clip.bounds.minX, y: point.y - clip.bounds.minY - insets.top),
                    CGSize(width: clip.bounds.width, height: height)
                )
            }

            override func mouseDragged(with event: NSEvent) {
                guard holdsThumb else { return super.mouseDragged(with: event) }
                if let (point, area) = screen(event) { state?.parent.scroll.drag(to: point.y, in: area.height) }
            }

            override func mouseUp(with event: NSEvent) {
                guard holdsThumb else { return super.mouseUp(with: event) }
                holdsThumb = false
                state?.parent.scroll.release()
            }

            override func mouseDown(with event: NSEvent) {
                click?.cancel()
                if let scroll = state?.parent.scroll, let (point, area) = screen(event), scroll.isThumb(point, in: area) {
                    holdsThumb = true
                    return scroll.grab(at: point.y)
                }
                state?.touched()
                let hadSelection = selectedRange().length > 0
                isLink = false
                // It returns when the button is let go.
                super.mouseDown(with: event)
                guard !isLink, !hadSelection, selectedRange().length == 0, event.clickCount == 1 else { return }
                let point = convert(event.locationInWindow, from: nil)
                let inside = CGPoint(x: point.x - textContainerOrigin.x, y: point.y - textContainerOrigin.y)
                guard let offset = textLayoutManager?.character(at: inside) else { return }
                // A second click selects the word.
                click = Task { [weak self] in
                    try? await Task.sleep(for: .seconds(NSEvent.doubleClickInterval))
                    guard !Task.isCancelled, let self, let state, window != nil, selectedRange().length == 0 else { return }
                    state.parent.onTap(state.parent.text.source(offset))
                }
            }

            override func menu(for event: NSEvent) -> NSMenu? {
                click?.cancel()
                let menu = super.menu(for: event) ?? NSMenu()
                guard state?.parent.noteRange(selectedRange()) != nil else { return menu }
                let item = menu.insertItem(withTitle: "Add to Notes", action: #selector(addNote), keyEquivalent: "", at: 0)
                item.target = self
                return menu
            }

            @objc private func addNote() {
                guard let state, let note = state.parent.noteRange(selectedRange()) else { return }
                state.parent.onAddNote(note)
                setSelectedRange(NSRange(location: selectedRange().location, length: 0))
            }
        }
    }
#endif
