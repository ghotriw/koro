#if os(macOS)
    import AppKit
    import SwiftUI

    extension TranscriptTextView: NSViewRepresentable {
        func makeCoordinator() -> Renderer { Renderer(self) }

        func makeNSView(context: Context) -> NSScrollView {
            let scroll = TranscriptScrollView()
            scroll.hasVerticalScroller = true
            scroll.drawsBackground = false

            // Use the same layout manager for glyph hit testing and scrolling.
            let view = TranscriptView(usingTextLayoutManager: false)
            view.renderer = context.coordinator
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

        func updateNSView(_ scroll: NSScrollView, context: Context) {
            guard let scroll = scroll as? TranscriptScrollView,
                let view = scroll.documentView as? TranscriptView, let storage = view.textStorage
            else { return }
            let name = Self.appearanceName(
                for: context.environment.colorScheme,
                contrast: context.environment.colorSchemeContrast
            )
            if scroll.appearance?.name != name {
                scroll.appearance = NSAppearance(named: name)
            }
            let initialLayout = !context.coordinator.hasRendered || context.coordinator.parent.text != text
            if initialLayout || context.coordinator.parent.activeRange != activeRange {
                scroll.pendingReveal = nil
            }
            // Silence between words clears the highlight while the line is still scrolling.
            if initialLayout { scroll.stopFollowing() }
            let navigating = context.coordinator.parent.noteNavigationID != noteNavigationID
            render(
                in: storage,
                coordinator: context.coordinator,
                allowsPlaybackFollowing: view.selectedRange().length == 0
            ) { range in
                if initialLayout || scroll.window == nil || scroll.contentView.bounds.isEmpty {
                    scroll.pendingReveal = range
                    scroll.needsLayout = true
                } else {
                    scroll.pendingReveal = nil
                    scroll.reveal(range, in: view, animated: !navigating)
                }
            }
        }

        // SwiftUI may restore the word before AppKit has sized the document to the clip view.
        private final class TranscriptScrollView: NSScrollView {
            var pendingReveal: NSRange?

            private var animation: Task<Void, Never>?
            private var targetY: CGFloat?

            func stopFollowing() {
                animation?.cancel()
                animation = nil
                targetY = nil
                pendingReveal = nil
            }

            func reveal(_ range: NSRange, in view: NSTextView, animated: Bool) {
                guard let manager = view.layoutManager else { return }
                manager.ensureLayout(forCharacterRange: range)
                let glyph = manager.glyphIndexForCharacter(at: range.location)
                let line = manager.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
                var bounds = contentView.bounds
                // Lazy layout may only have sized the document up to the active line.
                if line.maxY + bounds.height > view.bounds.height, let container = view.textContainer {
                    manager.ensureLayout(
                        forBoundingRect: NSRect(
                            x: 0, y: line.minY, width: bounds.width,
                            height: bounds.height), in: container)
                }
                let start = bounds.minY
                bounds.origin.y = min(
                    view.bounds.maxY - bounds.height,
                    view.textContainerOrigin.y + line.minY - bounds.height / 3)
                let end = contentView.constrainBoundsRect(bounds).minY

                // Subsequent words on the same line must not restart the animation.
                if animated && targetY == end { return }
                stopFollowing()
                guard animated, abs(end - start) > 0.5,
                    !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
                else {
                    view.scroll(bounds.origin)
                    return
                }

                targetY = end
                animation = Task { @MainActor [weak self, weak view] in
                    let began = CACurrentMediaTime()
                    while !Task.isCancelled {
                        guard let view, view.window != nil else { break }
                        let t = min(1, (CACurrentMediaTime() - began) / 0.6)
                        let y = end - (end - start) * (1 - t) * (1 - t) * (1 - t)
                        view.scroll(NSPoint(x: bounds.minX, y: y))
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
                reveal(range, in: view, animated: false)
            }
        }

        private final class TranscriptView: NSTextView {
            weak var renderer: Renderer?
            private var pendingClick: Task<Void, Never>?

            @objc func liveScroll(_ notification: Notification) {
                (enclosingScrollView as? TranscriptScrollView)?.stopFollowing()
                pendingClick?.cancel()
                renderer?.isInteracting = notification.name == NSScrollView.willStartLiveScrollNotification
                renderer?.lastUserInteraction = Date()
            }

            override func scrollWheel(with event: NSEvent) {
                (enclosingScrollView as? TranscriptScrollView)?.stopFollowing()
                pendingClick?.cancel()
                renderer?.lastUserInteraction = Date()
                super.scrollWheel(with: event)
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
                renderer?.lastUserInteraction = Date()
                super.keyDown(with: event)
            }

            private func playbackKey(for event: NSEvent) -> PlaybackKey? {
                guard event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty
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
                    event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty,
                    let range = word(at: convert(event.locationInWindow, from: nil))
                else { return }

                // Give a second click a chance to select the word without starting audio.
                pendingClick = Task { [weak self] in
                    do { try await Task.sleep(for: .seconds(NSEvent.doubleClickInterval)) } catch { return }
                    guard let self, window != nil, selectedRange().length == 0 else { return }
                    renderer?.parent.onWordTapped(range)
                }
            }

            private func word(at point: NSPoint) -> NSRange? {
                guard let layoutManager, let textContainer else { return nil }
                let origin = textContainerOrigin
                let location = NSPoint(x: point.x - origin.x, y: point.y - origin.y)
                let glyph = layoutManager.glyphIndex(for: location, in: textContainer)
                // glyphIndex returns the nearest glyph even in the empty margin.
                guard glyph < layoutManager.numberOfGlyphs,
                    layoutManager.boundingRect(
                        forGlyphRange: NSRange(location: glyph, length: 1),
                        in: textContainer
                    ).contains(location)
                else { return nil }
                let index = layoutManager.characterIndexForGlyph(at: glyph)
                let range = selectionRange(
                    forProposedRange: NSRange(location: index, length: 0), granularity: .selectByWord)
                guard NSLocationInRange(index, range),
                    (string as NSString).rangeOfCharacter(from: .alphanumerics, range: range).location != NSNotFound
                else { return nil }
                return range
            }

            override func menu(for event: NSEvent) -> NSMenu? {
                pendingClick?.cancel()
                let menu = super.menu(for: event) ?? NSMenu()
                guard selectedRanges.count == 1, selectedRange().length > 0 else { return menu }
                let item = menu.insertItem(
                    withTitle: "Add to Notes", action: #selector(addNote(_:)),
                    keyEquivalent: "", at: 0)
                item.target = self
                return menu
            }

            @objc private func addNote(_ sender: NSMenuItem) {
                let selection = selectedRange()
                renderer?.parent.addNote(in: string as NSString, range: selection)
                setSelectedRange(NSRange(location: selection.location, length: 0))
            }
        }
    }
#endif
