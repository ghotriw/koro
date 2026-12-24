#if os(macOS)
    import AppKit
    import BookImport
    import SwiftUI
    import Testing

    @testable import Koro
    @testable import KoroLibrary

    private func transcript() -> TranscriptTextView {
        TranscriptTextView(
            projection: MarkdownProjection.make(body: "👩🏽‍💻 **Привіт** *світ*"),
            fontSize: 20, lineSpacing: 1.2, fontDesign: .standard,
            textOpacity: 1, highlightColor: .yellow,
            onWordTapped: { _ in }
        )
    }

    @Test func noteUsesRenderedUTF16AfterEmojiAndTrimsWhitespace() {
        var view = transcript()
        let storage = NSTextStorage()
        view.render(in: storage, coordinator: .init(view)) { _, _ in }
        #expect(storage.string == "👩🏽‍💻 Привіт світ")
        var quotes: [String] = []
        view.onAddNote = { range, quote in
            #expect(range == NSRange(location: 8, length: 6))
            quotes.append(quote)
        }
        view.addNote(in: storage.string as NSString, range: NSRange(location: 7, length: 8))
        view.addNote(in: storage.string as NSString, range: NSRange(location: 7, length: 1))
        #expect(quotes == ["Привіт"])
    }

    @Test func removingOverlappingNotePreservesOtherUnderlineAndActiveWord() {
        var view = transcript()
        let storage = NSTextStorage()
        let first = NSRange(location: 8, length: 6)
        let second = NSRange(location: 15, length: 4)
        let renderer = TranscriptTextView.Renderer(view)
        view.noteRanges = [NSUnionRange(first, second), second, NSRange(location: NSNotFound, length: 1)]
        view.activeRange = first
        view.render(in: storage, coordinator: renderer) { _, _ in }
        view.noteRanges = [second]
        view.activeRange = second
        view.render(in: storage, coordinator: renderer) { _, _ in }
        #expect(storage.attribute(.underlineStyle, at: first.location, effectiveRange: nil) == nil)
        #expect(storage.attribute(.underlineStyle, at: second.location, effectiveRange: nil) != nil)
        #expect(renderer.highlightedRange == second)
        #expect(storage.attribute(.backgroundColor, at: second.location, effectiveRange: nil) == nil)
    }

    @Test func manualScrollingPausesFollowingButKeepsHighlighting() {
        var view = transcript()
        let storage = NSTextStorage()
        let renderer = TranscriptTextView.Renderer(view)
        var revealed: [NSRange] = []
        func update(_ location: Int) {
            view.activeRange = NSRange(location: location, length: 1)
            view.render(in: storage, coordinator: renderer) { range, _ in revealed.append(range) }
            #expect(renderer.highlightedRange == view.activeRange)
        }
        renderer.isInteracting = true
        update(8)
        renderer.isInteracting = false
        renderer.lastUserInteraction = .now
        update(9)
        #expect(revealed.isEmpty)
        renderer.lastUserInteraction = .now.addingTimeInterval(-4)
        update(10)
        #expect(revealed == [NSRange(location: 10, length: 1)])
    }

    @Test func explicitNoteNavigationRevealsPausedWordOncePerRequest() {
        var view = transcript()
        let storage = NSTextStorage()
        let renderer = TranscriptTextView.Renderer(view)
        let destination = NSRange(location: 15, length: 4)
        view.following = false
        var revealed: [NSRange] = []
        func update() {
            view.render(in: storage, coordinator: renderer) { range, _ in revealed.append(range) }
        }

        view.activeRange = NSRange(location: 8, length: 6)
        update()
        #expect(revealed.isEmpty)

        renderer.lastUserInteraction = .now
        view.activeRange = destination
        view.noteNavigationRange = destination
        view.noteNavigationID += 1
        update()
        update()
        #expect(revealed == [destination])

        view.noteNavigationID += 1
        update()
        #expect(revealed == [destination, destination])

        view.activeRange = NSRange(location: 8, length: 6)
        update()
        #expect(revealed.count == 2)
    }

    private enum RevealScenario: CaseIterable {
        case restoredMiddle, restoredEnd, playbackGap
    }

    @Test(arguments: RevealScenario.allCases)
    private func transcriptPositionsActiveLine(_ scenario: RevealScenario) async throws {
        let atEnd = scenario == .restoredEnd
        _ = NSApplication.shared
        let text = String(repeating: "👩🏽‍💻 **Привіт** *світ*\n", count: 300)
        let plain = MarkdownTextHelper.cleanText(from: text) as NSString
        let target = plain.range(
            of: "світ", options: atEnd ? .backwards : [],
            range: NSRange(location: plain.length / 2, length: plain.length / 2))
        let transcript = TranscriptTextView(
            projection: MarkdownProjection.make(body: text),
            activeRange: scenario == .playbackGap ? plain.range(of: "світ") : target,
            fontSize: 20, lineSpacing: 1.2, fontDesign: .standard,
            textOpacity: 1, highlightColor: .yellow, onWordTapped: { _ in }
        )
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 600, height: 400),
            styleMask: .borderless, backing: .buffered, defer: false)
        let host = NSHostingView(rootView: transcript)
        window.contentView = host
        host.layoutSubtreeIfNeeded()

        func findTextView(in view: NSView) -> NSTextView? {
            if let text = view as? NSTextView { return text }
            for child in view.subviews {
                if let text = findTextView(in: child) { return text }
            }
            return nil
        }

        let view = try #require(findTextView(in: host))
        let layout = try #require(view.textLayoutManager)
        let wordRange = try #require(layout.textRange(for: target))
        func linePosition() -> CGFloat {
            let line = layout.firstSegmentRect(for: wordRange) ?? .null
            return line.minY + view.textContainerOrigin.y - view.visibleRect.minY
        }
        if scenario == .playbackGap {
            host.rootView.activeRange = target
            host.layoutSubtreeIfNeeded()
            for _ in 0..<100 {
                if view.visibleRect.minY > 0 { break }
                try await Task.sleep(for: .milliseconds(10))
            }
            #expect(view.visibleRect.minY > 0)
            let transcriptView = try #require(view as? TranscriptTextView.TranscriptView)
            let renderer = try #require(transcriptView.renderer)
            #expect(renderer.highlightedRange == target)
            #expect(transcriptView.highlight != nil)
            host.rootView.activeRange = nil
            host.layoutSubtreeIfNeeded()
            #expect(renderer.highlightedRange == nil)
            #expect(transcriptView.highlight == nil)
            // The scroll animation lasts 0.6 s; a busy machine can take longer to draw its last frame.
            for _ in 0..<300 {
                if abs(linePosition() - view.visibleRect.height / 3) < 1 { break }
                try await Task.sleep(for: .milliseconds(10))
            }
        }
        let origin = view.textContainerOrigin
        let word = try #require(layout.firstSegmentRect(for: wordRange)).offsetBy(dx: origin.x, dy: origin.y)
        #expect(view.visibleRect.contains(word))
        if !atEnd {
            #expect(abs(linePosition() - view.visibleRect.height / 3) < 1)
        }
    }

    @Test func cachedMarkdownFollowsReaderAppearanceAndPreservesOpacity() throws {
        let text = MarkdownTextHelper.attributedString(
            from: "**Hello**", fontSize: 20, fontDesign: .standard, lineSpacing: 1.2, textOpacity: 0.75
        )
        let color = try #require(text.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor)
        let cases: [(ColorScheme, ColorSchemeContrast, NSAppearance.Name)] = [
            (.dark, .standard, .darkAqua),
            (.light, .standard, .aqua),
            (.light, .increased, .accessibilityHighContrastAqua),
            (.dark, .increased, .accessibilityHighContrastDarkAqua),
        ]
        for (scheme, contrast, expected) in cases {
            let name = TranscriptTextView.appearanceName(for: scheme, contrast: contrast)
            #expect(name == expected)
            let appearance = try #require(NSAppearance(named: name))
            appearance.performAsCurrentDrawingAppearance {
                let resolved = color.usingColorSpace(.genericGray)
                #expect(resolved?.whiteComponent == (scheme == .light ? 0 : 1))
                #expect(resolved?.alphaComponent == 0.75)
            }
        }
    }

    @Test(arguments: ReaderFontWeight.allCases)
    func markdownWeightPreservesRenderedTextAndItalic(_ weight: ReaderFontWeight) throws {
        let text = MarkdownTextHelper.attributedString(
            from: "🙂 **Привіт** ***світ***", fontSize: 20, fontDesign: .standard, fontWeight: weight,
            lineSpacing: 1.2, textOpacity: 1)
        #expect(text.string == "🙂 Привіт світ")
        let strong: NSFont.Weight = weight == .light ? .semibold : .bold
        let expected = NSFont.systemFont(ofSize: 20, weight: strong)
        let regular = try #require(text.attribute(.font, at: 0, effectiveRange: nil) as? NSFont)
        #expect(regular.fontName == NSFont.systemFont(ofSize: 20, weight: weight.systemWeight(bold: false)).fontName)
        let bold = try #require(text.attribute(.font, at: 3, effectiveRange: nil) as? NSFont)
        #expect(bold.fontName == expected.fontName)
        let italic = try #require(text.attribute(.font, at: text.length - 1, effectiveRange: nil) as? NSFont)
        #expect(italic.fontDescriptor.symbolicTraits.contains(.italic))
        #expect(italic.fontName.contains(weight == .light ? "Semibold" : "Bold"))
    }

    @Test func namedReaderFontsUseAvailableWeights() {
        #expect(!ReaderFontDesign.seravek.weights.contains(.light))
        #expect(ReaderFontDesign.georgia.weights == [.regular])
        #expect(ReaderFontDesign.georgia.font(size: 20, weight: .light, bold: true).fontName == "Georgia-Bold")
        #expect(
            ReaderFontDesign.avenir.font(size: 20, weight: .light, bold: true, italic: true).fontName
                == "AvenirNext-DemiBoldItalic")
        #expect(ReaderFontDesign.avenir.font(size: 20, weight: .medium).fontName == "AvenirNext-Medium")
    }

    @Test func missingMarkdownFaceIsRecheckedAfterCoreTextMatching() async {
        // Exercise the real Core Text callback with a locally installed family.
        var checks = 0
        let available = await ReaderFontDesign.georgia.prepare { name in
            guard name == "Georgia-BoldItalic" else { return true }
            checks += 1
            return false
        }
        #expect(!available)
        #expect(checks == 2)
    }

    @Test func everyNamedReaderFontChecksAvailability() async {
        for design in ReaderFontDesign.allCases {
            var names = Set<String>()
            let available = await design.prepare { name in
                names.insert(name)
                return true
            }
            #expect(available)
            switch design {
            case .standard, .serif, .rounded, .monospaced: #expect(names.isEmpty)
            default: #expect(names.count >= 4)
            }
        }
    }

    @Test func highlightedTextStyleChangesWithoutScrollingOrChangingMarkdown() throws {
        let view = NSTextView(usingTextLayoutManager: true)
        let storage = try #require(view.textStorage)
        let manager = try #require(view.textLayoutManager)
        var model = transcript()
        let renderer = TranscriptTextView.Renderer(model)
        let first = NSRange(location: 8, length: 6)
        var reveals = 0
        func render(_ scheme: ColorScheme) {
            model.render(in: storage, coordinator: renderer, layoutManager: manager, scheme: scheme) { _, _ in
                reveals += 1
            }
        }
        func ink(_ range: NSRange) -> NSColor? {
            storage.attribute(.foregroundColor, at: range.location, effectiveRange: nil) as? NSColor
        }
        render(.dark)
        let original = NSAttributedString(attributedString: storage)
        model.activeRange = first
        render(.dark)
        #expect(ink(first) == .white)
        model.highlightedTextOpacity = 0.6
        render(.dark)
        #expect(ink(first) == NSColor.white.withAlphaComponent(0.6))
        model.invertHighlightedText = true
        render(.dark)
        #expect(ink(first) == NSColor.black.withAlphaComponent(0.6))
        render(.light)
        #expect(ink(first) == NSColor.white.withAlphaComponent(0.6))
        #expect(reveals == 1)
        let second = NSRange(location: 15, length: 4)
        model.activeRange = second
        render(.light)
        #expect(ink(first) == original.attribute(.foregroundColor, at: first.location, effectiveRange: nil) as? NSColor)
        #expect(ink(second) == NSColor.white.withAlphaComponent(0.6))
        model.activeRange = nil
        render(.light)
        #expect(storage.isEqual(to: original))
    }

    private struct NoticeMarker: NSViewRepresentable {
        var isPlayer = false
        func makeNSView(context: Context) -> NSView {
            let view = Marker()
            view.isPlayer = isPlayer
            return view
        }
        func updateNSView(_ view: NSView, context: Context) {}
        final class Marker: NSView { var isPlayer = false }
    }

    private struct PlaybackScreen: View {
        var transcript: TranscriptTextView
        var player: PlaybackViewModel?
        var progress = 0.0
        var noticeHeight: CGFloat = 0
        var body: some View {
            transcript.withReaderBar(noticeHeight: noticeHeight) {
                if let player {
                    PlayerBar(
                        viewModel: player, scheme: .dark, hasSource: true, canPlay: true,
                        canMove: { _ in true }, move: { _ in }, toggle: {}
                    )
                    .background { NoticeMarker(isPlayer: true) }
                } else {
                    Capsule().scaleEffect(x: progress, y: 1, anchor: .leading).frame(height: 84)
                }
            } notices: {
                if noticeHeight > 0 {
                    PreparingSpeechNotice().background { NoticeMarker() }.padding(.bottom, 12)
                }
            }
            .ignoresSafeArea()
        }
    }

    private func playbackWindow(player: PlaybackViewModel? = nil) async throws -> (
        NSWindow, NSHostingView<PlaybackScreen>, NSScrollView, [NSTextCheckingResult]
    ) {
        _ = NSApplication.shared
        var model = TranscriptTextView(
            projection: MarkdownProjection.make(
                body: String(repeating: "👩🏽‍💻 **Привіт** *світ* hello again\n", count: 500)),
            fontSize: 20, lineSpacing: 1.2, fontDesign: .standard, textOpacity: 1, highlightColor: .yellow,
            onWordTapped: { _ in })
        let plain = model.projection.text as NSString
        let words = try NSRegularExpression(pattern: "\\p{L}+").matches(
            in: plain as String, range: NSRange(location: 0, length: plain.length))
        model.activeRange = words[800].range
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 600, height: 403),
            styleMask: [.titled, .fullSizeContentView], backing: .buffered, defer: false)
        window.toolbar = NSToolbar(identifier: "Reader")
        let host = NSHostingView(rootView: PlaybackScreen(transcript: model, player: player))
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        func findScroll(in view: NSView) -> NSScrollView? {
            if let scroll = view as? NSScrollView { return scroll }
            for child in view.subviews {
                if let scroll = findScroll(in: child) { return scroll }
            }
            return nil
        }
        let scroll = try #require(findScroll(in: host))
        try await Task.sleep(for: .milliseconds(200))
        host.layoutSubtreeIfNeeded()
        return (window, host, scroll, words)
    }

    @Test func persistentNoticesExtendTheScrollableEndAboveThePlayer() async throws {
        let entry = Entry(title: "Chapter", body: "Hello", sortOrder: 0, folder: nil)
        let (window, host, scroll, _) = try await playbackWindow(player: PlaybackViewModel(entry: entry))
        defer { window.orderOut(nil) }
        func marker(in view: NSView, player: Bool) -> NSView? {
            if let marker = view as? NoticeMarker.Marker, marker.isPlayer == player { return marker }
            for child in view.subviews {
                if let found = marker(in: child, player: player) { return found }
            }
            return nil
        }
        let bar = try #require(marker(in: host, player: true))
        let original = bar.convert(bar.bounds, to: nil)
        let initial = scroll.contentInsets.bottom
        #expect(original.height == 84)
        for height: CGFloat in [56, 100, 0] {
            host.rootView.noticeHeight = height
            try await Task.sleep(for: .milliseconds(150))
            host.layoutSubtreeIfNeeded()
            #expect(scroll.contentInsets.bottom == initial)
            var end = scroll.contentView.bounds
            end.origin.y = 1_000_000
            let limit = scroll.contentView.constrainBoundsRect(end)
            let document = try #require(scroll.documentView)
            #expect(abs(limit.maxY - document.frame.maxY - initial - height) < 1)
            #expect(bar.convert(bar.bounds, to: nil) == original)
            if height > 0 {
                let notice = try #require(marker(in: host, player: false))
                let frame = notice.convert(notice.bounds, to: nil)
                #expect(frame.minY >= original.maxY + 12)
            }
        }
    }

    @Test func advancingWordBehindToolbarScrollsBackIntoView() async throws {
        let (window, host, scroll, words) = try await playbackWindow()
        defer { window.orderOut(nil) }
        let text = try #require(scroll.documentView as? NSTextView)
        let manager = try #require(text.textLayoutManager)
        let word = try #require(manager.textRange(for: words[801].range))
        let line = try #require(manager.firstSegmentRect(for: word))
        let y = line.minY + text.textContainerOrigin.y

        // The line is inside the clip view, but covered by the toolbar.
        scroll.contentView.scroll(to: CGPoint(x: 0, y: y - 3))
        func visibleTop() -> CGFloat { scroll.contentView.bounds.minY + scroll.contentInsets.top }
        #expect(y + line.height < visibleTop())
        host.rootView.transcript.activeRange = words[801].range
        host.layoutSubtreeIfNeeded()
        for _ in 0..<100 {
            if y >= visibleTop() { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(y >= visibleTop())
    }

    @Test func forwardPlaybackKeepsScrollingForward() async throws {
        let (window, host, scroll, words) = try await playbackWindow()
        defer { window.orderOut(nil) }
        if let scroller = scroll.verticalScroller, !scroller.isHidden {
            #expect(scroller.frame.maxY <= host.bounds.height - 84)
        }
        #expect(scroll.contentView.frame.height == host.bounds.height)
        #expect(scroll.contentInsets.top > 0)
        #expect(scroll.contentInsets.top == scroll.safeAreaInsets.top)
        #expect(scroll.contentInsets.bottom == 84)
        let document = try #require(scroll.documentView)
        var end = scroll.contentView.bounds
        end.origin.y = document.bounds.maxY
        #expect(scroll.contentView.constrainBoundsRect(end).maxY >= document.bounds.maxY + 83)
        // Simulate a viewport correction while the next spoken word is still on this line.
        scroll.contentView.scroll(to: CGPoint(x: 0, y: scroll.contentView.bounds.minY + 8))
        let start = scroll.contentView.bounds.minY
        var last = start
        for word in words[801...816] {
            host.rootView.transcript.activeRange = word.range
            host.layoutSubtreeIfNeeded()
            for _ in 0..<6 {
                host.rootView.progress += 0.005
                host.layoutSubtreeIfNeeded()
                let y = scroll.contentView.bounds.minY
                #expect(y >= last - 0.5)
                last = y
                try await Task.sleep(for: .milliseconds(20))
            }
        }
        #expect(last > start)
        host.rootView.transcript.activeRange = words[760].range
        host.layoutSubtreeIfNeeded()
        for _ in 0..<100 {
            if scroll.contentView.bounds.minY < start { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(scroll.contentView.bounds.minY < start)
    }
#endif
