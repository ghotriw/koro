#if os(macOS)
    import AppKit
    import SwiftUI

    extension TranscriptTextView: View {
        var body: some View {
            withReaderBar { EmptyView() }
        }

        func withReaderBar<Bar: View>(noticeHeight: CGFloat = 0, @ViewBuilder _ bar: () -> Bar) -> some View {
            ReaderController(transcript: self, bar: bar(), noticeHeight: noticeHeight)
        }

        func withReaderBar<Bar: View, Notices: View>(
            noticeHeight: CGFloat, @ViewBuilder _ bar: () -> Bar, @ViewBuilder notices: () -> Notices
        ) -> some View {
            ReaderLayout(transcript: self, bar: bar(), notices: notices(), noticeHeight: noticeHeight)
        }

        private struct ReaderLayout<Bar: View, Notices: View>: View {
            let transcript: TranscriptTextView
            let bar: Bar
            let notices: Notices
            let noticeHeight: CGFloat
            @State private var barHeight: CGFloat?

            var body: some View {
                transcript.withReaderBar(noticeHeight: noticeHeight) {
                    bar.frame(maxWidth: .infinity)
                        .onGeometryChange(for: CGFloat.self) {
                            $0.size.height
                        } action: {
                            barHeight = $0
                        }
                }
                .overlay(alignment: .bottom) {
                    if let barHeight {
                        notices.padding(.bottom, barHeight)
                    }
                }
            }
        }

        /// The bar fills the width. The split view takes its width from the accessory's, so a bar that sizes to its
        /// content (the 52-point audio button) would shrink the whole text to that width.
        private struct Wide<Content: View>: View {
            let content: Content
            var body: some View { content.frame(maxWidth: .infinity) }
        }

        // AppKit tracks the scroll edge when the scroll view is the item's content view.
        private struct ReaderController<Bar: View>: NSViewControllerRepresentable {
            let transcript: TranscriptTextView
            let bar: Bar
            let noticeHeight: CGFloat

            func makeCoordinator() -> Renderer { Renderer(transcript) }

            func makeNSViewController(context: Context) -> NSSplitViewController {
                let controller = NSSplitViewController()
                let page = NSViewController()
                page.view = transcript.makeScrollView(renderer: context.coordinator)
                let item = NSSplitViewItem(viewController: page)
                item.automaticallyAdjustsSafeAreaInsets = true
                controller.addSplitViewItem(item)
                guard Bar.self != EmptyView.self else { return controller }
                let accessory = NSSplitViewItemAccessoryViewController()
                accessory.automaticallyAppliesContentInsets = false
                accessory.view = NSHostingView(rootView: Wide(content: bar))
                item.bottomAlignedAccessoryViewControllers = [accessory]
                return controller
            }

            func updateNSViewController(_ controller: NSSplitViewController, context: Context) {
                guard let item = controller.splitViewItems.first,
                    let scroll = item.viewController.view as? TranscriptScrollView
                else { return }
                let host = item.bottomAlignedAccessoryViewControllers.first?.view as? NSHostingView<Wide<Bar>>
                host?.rootView = Wide(content: bar)
                scroll.noticeHeight = noticeHeight
                transcript.update(scroll, renderer: context.coordinator, environment: context.environment)
            }
        }

        private func makeScrollView(renderer: Renderer) -> TranscriptScrollView {
            let scroll = TranscriptScrollView()
            scroll.contentView = TranscriptClipView()
            scroll.hasVerticalScroller = true
            scroll.drawsBackground = false

            let view = TranscriptView(usingTextLayoutManager: true)
            view.renderer = renderer
            view.usesAdaptiveColorMappingForDarkAppearance = false
            view.isEditable = false
            view.isSelectable = true
            view.drawsBackground = false
            view.textContainerInset = NSSize(width: 20, height: 12)
            view.isVerticallyResizable = true
            view.isHorizontallyResizable = false
            view.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
            view.autoresizingMask = [.width]
            view.textContainer?.widthTracksTextView = true
            scroll.documentView = view
            scroll.contentView.postsBoundsChangedNotifications = true
            NotificationCenter.default.addObserver(
                view, selector: #selector(TranscriptView.boundsChanged(_:)),
                name: NSView.boundsDidChangeNotification, object: scroll.contentView)
            NotificationCenter.default.addObserver(
                view, selector: #selector(TranscriptView.liveScroll(_:)),
                name: NSScrollView.willStartLiveScrollNotification, object: scroll)
            NotificationCenter.default.addObserver(
                view, selector: #selector(TranscriptView.liveScroll(_:)),
                name: NSScrollView.didEndLiveScrollNotification, object: scroll)
            return scroll
        }

        static func appearanceName(for scheme: ColorScheme, contrast: ColorSchemeContrast) -> NSAppearance.Name {
            if contrast == .increased {
                return scheme == .dark ? .accessibilityHighContrastDarkAqua : .accessibilityHighContrastAqua
            }
            return scheme == .dark ? .darkAqua : .aqua
        }

        private func update(_ scroll: TranscriptScrollView, renderer: Renderer, environment: EnvironmentValues) {
            guard let view = scroll.documentView as? TranscriptView, let storage = view.textStorage else { return }
            let name = Self.appearanceName(
                for: environment.colorScheme,
                contrast: environment.colorSchemeContrast
            )
            if scroll.appearance?.name != name {
                scroll.appearance = NSAppearance(named: name)
            }
            let initialLayout = !renderer.hasRendered || renderer.parent.projection != projection
            if initialLayout || renderer.parent.activeRange != activeRange {
                scroll.pendingReveal = nil
                scroll.correction?.cancel()
            }
            // Silence between words clears the highlight while the line is still scrolling.
            if initialLayout { scroll.stopFollowing() }
            let navigating = renderer.parent.noteNavigationID != noteNavigationID
            render(
                in: storage,
                coordinator: renderer,
                layoutManager: view.textLayoutManager, scheme: environment.colorScheme
            ) { range, reason in
                if initialLayout || scroll.window == nil || scroll.contentView.bounds.isEmpty {
                    scroll.pendingReveal = range
                    scroll.needsLayout = true
                } else {
                    scroll.pendingReveal = nil
                    scroll.reveal(range, reason: reason, in: view, animated: renderer.hasRevealedWord && !navigating)
                }
            }
            renderer.reveal = { [weak scroll, weak view] range in
                guard let scroll, let view, view.window != nil else { return false }
                scroll.reveal(range, reason: .follow, in: view, animated: true)
                return true
            }
            view.refreshHighlight()
        }

        // Extending the safe area would move the scroll edge and the player divider above the notice.
        private final class TranscriptClipView: NSClipView {
            var noticeHeight: CGFloat = 0

            override var documentRect: NSRect {
                var rect = super.documentRect
                rect.size.height += noticeHeight
                return rect
            }
        }

        // SwiftUI may restore the word before AppKit has sized the document to the clip view.
        final class TranscriptScrollView: NSScrollView {
            var noticeHeight: CGFloat = 0 {
                didSet {
                    guard oldValue != noticeHeight, let clip = contentView as? TranscriptClipView else { return }
                    clip.noticeHeight = noticeHeight
                    let bounds = clip.constrainBoundsRect(clip.bounds)
                    if bounds.origin != clip.bounds.origin { clip.scroll(to: bounds.origin) }
                    reflectScrolledClipView(clip)
                }
            }
            var pendingReveal: NSRange?

            var correction: Task<Void, Never>?
            private var animation: Task<Void, Never>?
            private var targetY: CGFloat?
            private var followedWord: NSRange?

            func stopFollowing() {
                correction?.cancel()
                correction = nil
                animation?.cancel()
                animation = nil
                targetY = nil
                followedWord = nil
                pendingReveal = nil
            }

            private func revealOrigin(for rect: CGRect, in view: NSTextView) -> CGPoint {
                var bounds = contentView.bounds
                let height = max(0, bounds.height - contentInsets.top - contentInsets.bottom - noticeHeight)
                bounds.origin.y = view.textContainerOrigin.y + rect.minY - contentInsets.top - height / 3
                return contentView.constrainBoundsRect(bounds).origin
            }

            func reveal(_ range: NSRange, reason: RevealReason, in view: TranscriptView, animated: Bool) {
                guard let manager = view.textLayoutManager, let word = manager.textRange(for: range) else { return }
                manager.ensureLayoutThrough(word, reason: reason)
                if !animated { manager.textViewportLayoutController.layoutViewport() }
                guard let line = manager.firstSegmentRect(for: word) else { return }
                let bounds = contentView.bounds
                if line.maxY + bounds.height > view.bounds.height {
                    manager.ensureLayout(for: CGRect(x: 0, y: line.minY, width: bounds.width, height: bounds.height))
                    // AppKit updates the document height separately from TextKit layout.
                    view.layoutSubtreeIfNeeded()
                }
                let start = contentView.bounds.minY
                let destination = revealOrigin(for: line, in: view)
                let end = destination.y

                // Subsequent words on the same line must not restart the animation.
                if animated, let targetY, abs(targetY - end) < 0.5 {
                    followedWord = range
                    return
                }
                let advancing = animated && followedWord.map { range.location > $0.location } == true
                stopFollowing()
                followedWord = range
                // Keep TextKit's viewport correction only while the full line is clear of both bars.
                if advancing && end < start {
                    let visibleTop = contentView.bounds.minY + contentInsets.top
                    let visibleBottom = contentView.bounds.maxY - contentInsets.bottom - noticeHeight
                    let originY = view.textContainerOrigin.y
                    if line.minY + originY >= visibleTop && line.maxY + originY <= visibleBottom { return }
                }
                // Flying over many screens would show text that is not laid out: a far word is a jump.
                let animated = animated && abs(end - start) <= 2 * bounds.height
                guard animated, abs(end - start) > 0.5,
                    !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
                else {
                    view.scroll(destination)
                    if !animated, window != nil {
                        correction = manager.settleReveal(of: word) { [weak self, weak view] rect in
                            guard let self, let view, view.window != nil else { return false }
                            defer { view.refreshHighlight() }
                            let next = self.revealOrigin(for: rect, in: view)
                            guard abs(next.y - self.contentView.bounds.minY) > 0.5 else { return false }
                            view.scroll(next)
                            return true
                        }
                    }
                    return
                }

                targetY = end
                animation = Task { @MainActor [weak self, weak view] in
                    let began = CACurrentMediaTime()
                    while !Task.isCancelled {
                        guard let view, view.window != nil else { break }
                        let t = min(1, (CACurrentMediaTime() - began) / 0.6)
                        let y = end - (end - start) * (1 - t) * (1 - t) * (1 - t)
                        // A layout pass may already have moved the clip view ahead of this frame.
                        let current = self?.contentView.bounds.minY ?? start
                        if end > start ? y > current : y < current {
                            view.scroll(NSPoint(x: bounds.minX, y: y))
                        }
                        if t == 1 { break }
                        try? await Task.sleep(for: .milliseconds(16))
                    }
                    if !Task.isCancelled { self?.targetY = nil }
                }
            }

            override func viewDidMoveToWindow() {
                super.viewDidMoveToWindow()
                if pendingReveal != nil { needsLayout = true }
            }

            override func layout() {
                super.layout()
                guard let range = pendingReveal, window != nil, !contentView.bounds.isEmpty,
                    let view = documentView as? TranscriptView, view.bounds.width > 0
                else { return }
                pendingReveal = nil
                reveal(range, reason: .jump, in: view, animated: false)
            }
        }

        final class TranscriptView: NSTextView {
            weak var renderer: Renderer?
            private(set) var highlight: CGPath?
            private var highlightColor: HighlightColor?

            func refreshHighlight() {
                let path = renderer?.highlightedRange.flatMap {
                    textLayoutManager?.highlightPath(for: $0, origin: textContainerOrigin)
                }
                let color = renderer?.parent.highlightColor
                guard path != highlight || color != highlightColor else { return }
                if let highlight { setNeedsDisplay(highlight.boundingBoxOfPath) }
                highlight = path
                highlightColor = color
                if let path { setNeedsDisplay(path.boundingBoxOfPath) }
            }

            override func layout() {
                super.layout()
                refreshHighlight()
            }

            override func draw(_ dirtyRect: NSRect) {
                if let highlight, let highlightColor, let context = NSGraphicsContext.current?.cgContext {
                    context.saveGState()
                    context.setFillColor(highlightColor.uiColor.withAlphaComponent(0.4).cgColor)
                    context.addPath(highlight)
                    context.fillPath()
                    context.restoreGState()
                }
                super.draw(dirtyRect)
            }

            private var pendingClick: Task<Void, Never>?

            @objc func liveScroll(_ notification: Notification) {
                (enclosingScrollView as? TranscriptScrollView)?.stopFollowing()
                pendingClick?.cancel()
                renderer?.isInteracting = notification.name == NSScrollView.willStartLiveScrollNotification
                if notification.name == NSScrollView.willStartLiveScrollNotification { markScrollBaseline() }
                renderer?.lastUserInteraction = Date()
                if notification.name == NSScrollView.didEndLiveScrollNotification { scheduleVisibleOffsetReport() }
            }

            private var pendingReport: Task<Void, Never>?
            /// Where the view was when the interaction that may scroll it began. A key that scrolls nothing (Cmd+C,
            /// Shift+arrow) must not report that scrolling stopped.
            private var scrollBaseline: NSPoint?
            /// The interaction moved the view, and `onScrollStarted` was called for it.
            private var scrollStarted = false

            override func setSelectedRanges(
                _ ranges: [NSValue], affinity: NSSelectionAffinity, stillSelecting: Bool
            ) {
                super.setSelectedRanges(ranges, affinity: affinity, stillSelecting: stillSelecting)
                renderer?.hasSelection = selectedRange().length > 0
            }

            func markScrollBaseline() {
                if scrollBaseline == nil { scrollBaseline = enclosingScrollView?.contentView.bounds.origin }
            }

            /// Reports once the view has been still for a moment: wheel events without a live scroll and keyboard
            /// scrolling end without any notification.
            func scheduleVisibleOffsetReport() {
                pendingReport?.cancel()
                pendingReport = Task { [weak self] in
                    try? await Task.sleep(for: .milliseconds(150))
                    guard !Task.isCancelled else { return }
                    self?.reportVisibleOffset()
                }
            }

            /// The character nearest to `point` (view coordinates), also on a space or an empty line.
            func nearestOffset(to point: NSPoint) -> Int? {
                guard let manager = textLayoutManager, let content = manager.textContentManager else { return nil }
                let origin = textContainerOrigin
                let local = CGPoint(x: point.x - origin.x, y: point.y - origin.y)
                guard let fragment = manager.textLayoutFragment(for: local), let element = fragment.textElement,
                    let range = element.elementRange
                else { return nil }
                let frame = fragment.layoutFragmentFrame
                let inFragment = CGPoint(x: local.x - frame.minX, y: local.y - frame.minY)
                let lines = fragment.textLineFragments
                guard
                    let line = lines.first(where: { $0.typographicBounds.maxY >= inFragment.y }) ?? lines.last
                else { return content.offset(from: content.documentRange.location, to: range.location) }
                let index = line.characterIndex(
                    for: CGPoint(
                        x: inFragment.x - line.typographicBounds.minX, y: inFragment.y - line.typographicBounds.minY))
                let base = content.offset(from: content.documentRange.location, to: range.location)
                return max(
                    0,
                    min(
                        base + index,
                        content.offset(from: content.documentRange.location, to: content.documentRange.endLocation)))
            }

            private var pendingShownReport: Task<Void, Never>?

            /// Any move of the visible area, the user's or ours: reports the shown place once it is still.
            @objc func boundsChanged(_ notification: Notification) {
                if let scrollBaseline, !scrollStarted, enclosingScrollView?.contentView.bounds.origin != scrollBaseline
                {
                    scrollStarted = true
                    renderer?.parent.onScrollStarted()
                }
                pendingShownReport?.cancel()
                pendingShownReport = Task { [weak self] in
                    try? await Task.sleep(for: .milliseconds(150))
                    guard !Task.isCancelled, let self, let offset = self.readingLineOffset() else { return }
                    self.renderer?.parent.shownOffset(offset)
                }
            }

            /// The text at the reveal line, a third of the way down: where `reveal` puts a place.
            private func readingLineOffset() -> Int? {
                guard let scroll = enclosingScrollView else { return nil }
                let bounds = scroll.contentView.bounds
                let height = max(
                    0,
                    bounds.height - scroll.contentInsets.top - scroll.contentInsets.bottom
                        - ((scroll as? TranscriptScrollView)?.noticeHeight ?? 0))
                let point = NSPoint(
                    x: textContainerOrigin.x + 1, y: bounds.minY + scroll.contentInsets.top + height / 3 + 1)
                return nearestOffset(to: point) ?? word(at: point)?.location
            }

            /// The place the user scrolled to.
            private func reportVisibleOffset() {
                let origin = enclosingScrollView?.contentView.bounds.origin
                let moved = TranscriptTextView.scrolled(from: scrollBaseline, to: origin)
                // Back where it began it stopped there too.
                let reports = moved || scrollStarted
                scrollBaseline = nil
                scrollStarted = false
                if reports, let offset = readingLineOffset() { renderer?.parent.visibleOffset(offset) }
            }

            override func scrollWheel(with event: NSEvent) {
                (enclosingScrollView as? TranscriptScrollView)?.stopFollowing()
                pendingClick?.cancel()
                markScrollBaseline()
                renderer?.lastUserInteraction = Date()
                super.scrollWheel(with: event)
                scheduleVisibleOffsetReport()
            }

            override func keyDown(with event: NSEvent) {
                // A focused text view gets plain keys before SwiftUI's shortcuts, so handle them here.
                if let key = playbackKey(for: event) {
                    // The latest interaction wins over a word click still waiting out the double-click interval.
                    pendingClick?.cancel()
                    renderer?.parent.onPlaybackKey(key)
                    return
                }
                (enclosingScrollView as? TranscriptScrollView)?.stopFollowing()
                pendingClick?.cancel()
                markScrollBaseline()
                renderer?.lastUserInteraction = Date()
                super.keyDown(with: event)
                scheduleVisibleOffsetReport()
            }

            private func playbackKey(for event: NSEvent) -> PlaybackKey? {
                guard renderer?.parent.handlesPlaybackKeys == true,
                    event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty
                else { return nil }
                switch event.specialKey {
                case .leftArrow: return .skipBackward
                case .rightArrow: return .skipForward
                default: break
                }
                return event.charactersIgnoringModifiers == " " && !event.isARepeat ? .togglePlayback : nil
            }

            override func mouseDown(with event: NSEvent) {
                (enclosingScrollView as? TranscriptScrollView)?.stopFollowing()
                pendingClick?.cancel()
                let hadSelection = selectedRange().length > 0
                renderer?.isInteracting = true
                // AppKit tracks dragging and multi-click selection inside mouseDown.
                super.mouseDown(with: event)
                renderer?.isInteracting = false
                renderer?.lastUserInteraction = Date()
                guard !hadSelection, selectedRange().length == 0, event.clickCount == 1,
                    event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty
                else { return }
                let point = convert(event.locationInWindow, from: nil)
                let character = character(at: point)
                let range = word(at: point)
                guard character != nil || range != nil else { return }

                // Give a second click a chance to select the word without starting audio.
                pendingClick = Task { [weak self] in
                    do { try await Task.sleep(for: .seconds(NSEvent.doubleClickInterval)) } catch { return }
                    guard let self, window != nil, selectedRange().length == 0 else { return }
                    // A note reference first: its label may have no word in it (`*`, `†`).
                    if let character, renderer?.parent.characterTapped(character) == true { return }
                    if let range { renderer?.parent.wordTapped(range) }
                }
            }

            func character(at point: NSPoint) -> Int? {
                let origin = textContainerOrigin
                return textLayoutManager?.characterOffset(at: CGPoint(x: point.x - origin.x, y: point.y - origin.y))
            }

            func word(at point: NSPoint) -> NSRange? {
                let origin = textContainerOrigin
                return textLayoutManager?.wordRange(at: CGPoint(x: point.x - origin.x, y: point.y - origin.y))
            }

            override func menu(for event: NSEvent) -> NSMenu? {
                pendingClick?.cancel()
                let menu = super.menu(for: event) ?? NSMenu()
                guard selectedRanges.count == 1, selectedRange().length > 0,
                    renderer?.parent.canAddNote(displayedRange: selectedRange()) == true
                else { return menu }
                let item = menu.insertItem(
                    withTitle: "Add to Notes", action: #selector(addNote(_:)),
                    keyEquivalent: "", at: 0)
                item.target = self
                return menu
            }

            @objc private func addNote(_ sender: NSMenuItem) {
                let selection = selectedRange()
                renderer?.parent.addNote(displayedRange: selection)
                setSelectedRange(NSRange(location: selection.location, length: 0))
            }
        }
    }
#endif
