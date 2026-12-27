#if os(macOS)
    import SwiftUI

    extension ReaderTextView: NSViewRepresentable {
        func makeCoordinator() -> State { State(self) }

        func makeNSView(context: Context) -> ScrollView {
            let view = TextView(usingTextLayoutManager: true)
            view.state = context.coordinator
            view.isEditable = false
            view.isSelectable = true
            view.drawsBackground = false
            view.textContainerInset = NSSize(width: 20, height: 12)
            view.isVerticallyResizable = true
            view.autoresizingMask = [.width]
            view.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude)
            view.textContainer?.widthTracksTextView = true
            let scroll = ScrollView()
            scroll.hasVerticalScroller = true
            scroll.drawsBackground = false
            scroll.documentView = view
            return scroll
        }

        func updateNSView(_ scroll: ScrollView, context: Context) {
            guard let view = scroll.documentView as? TextView, let storage = view.textStorage,
                let target = update(storage, context.coordinator)
            else { return }
            context.coordinator.correction?.cancel()
            scroll.pending = target
            scroll.needsLayout = true
        }

        final class ScrollView: NSScrollView {
            /// A place to show once the view has a size.
            var pending: NSRange?
            private var width: CGFloat = 0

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
                // Once, and not for every step while the user drags the edge.
                if !inLiveResize { keepPlace() }
                guard let target = pending, window != nil, !contentView.bounds.isEmpty,
                    let view = documentView as? TextView, view.bounds.width > 0
                else { return }
                pending = nil
                show(target, in: view)
            }

            private func show(_ target: NSRange, in view: TextView) {
                guard let manager = view.textLayoutManager, let range = manager.textRange(target),
                    let line = manager.lineAfterLayout(of: range)
                else { return }
                // AppKit makes the view as high as the text only here.
                view.layoutSubtreeIfNeeded()
                scroll(view, to: line)
                view.state?.correction = settle { [weak self, weak view] in
                    guard let self, let view, view.window != nil else { return false }
                    manager.textViewportLayoutController.layoutViewport()
                    guard let line = manager.firstLine(of: range) else { return false }
                    return scroll(view, to: line)
                }
            }

            /// Says whether the view moved.
            @discardableResult
            private func scroll(_ view: NSTextView, to line: CGRect) -> Bool {
                var bounds = contentView.bounds
                bounds.origin.y = view.textContainerOrigin.y + line.minY - contentInsets.top - readingLine
                let target = contentView.constrainBoundsRect(bounds).origin
                guard abs(target.y - contentView.bounds.minY) > 0.5 else { return false }
                view.scroll(target)
                return true
            }

            /// From the top of what the bars leave free.
            var readingLine: CGFloat {
                max(0, contentView.bounds.height - contentInsets.top - contentInsets.bottom) * ReaderTextView.line
            }
        }

        final class TextView: NSTextView {
            var state: State?
            private var click: Task<Void, Never>?
            private var report: Task<Void, Never>?
            /// Where the view was before the user began to scroll: a key can scroll nothing.
            private var baseline: CGFloat?
            /// The user holds the scroll bar, or the text still moves by itself.
            private var isLive = false

            override func scrollWheel(with event: NSEvent) {
                userScrolls()
                super.scrollWheel(with: event)
            }

            override func keyDown(with event: NSEvent) {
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
                // The scroll bar sends the text view no events.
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
                state?.correction?.cancel()
                if baseline == nil { baseline = enclosingScrollView?.contentView.bounds.minY }
                scheduleReport()
            }

            @objc private func moved() { if baseline != nil { scheduleReport() } }

            /// Once the view has been still for a moment: the wheel and the keys do not say when they are done.
            private func scheduleReport() {
                report?.cancel()
                report = Task { [weak self] in
                    try? await Task.sleep(for: .milliseconds(200))
                    if !Task.isCancelled { self?.reportPlace() }
                }
            }

            private func reportPlace() {
                // While the scroll bar is held the user only looks; its end reports.
                guard !isLive, let state, let scroll = enclosingScrollView as? ScrollView else { return }
                let y = scroll.contentView.bounds.minY
                defer { baseline = nil }
                guard y != baseline else { return }
                let line = y + scroll.contentInsets.top + scroll.readingLine
                let point = CGPoint(x: 1, y: line - textContainerOrigin.y + 1)
                guard let offset = textLayoutManager?.nearestOffset(to: point) else { return }
                state.read(offset)
            }

            override func mouseDown(with event: NSEvent) {
                click?.cancel()
                let hadSelection = selectedRange().length > 0
                // It returns when the button is let go.
                super.mouseDown(with: event)
                guard !hadSelection, selectedRange().length == 0, event.clickCount == 1 else { return }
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
