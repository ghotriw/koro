@testable import KoroLibrary

#if os(macOS)
    import AppKit
    import SwiftUI
    import Testing

    @testable import Koro

    @Test(arguments: ["📚 Café\nresemble", "📚 **Café**\nresemble"])
    @MainActor
    func transcriptClicksUseRenderedUTF16OffsetsAndIgnoreMargins(markdown: String) throws {
        let view = TranscriptTextView.TranscriptView(usingTextLayoutManager: true)
        view.frame = CGRect(x: 0, y: 0, width: 500, height: 300)
        view.textContainerInset = NSSize(width: 20, height: 12)
        let rendered = MarkdownTextHelper.attributedString(
            from: markdown, fontSize: 18, fontDesign: .standard, lineSpacing: 1.5, textOpacity: 1)
        let storage = try #require(view.textStorage)
        storage.setAttributedString(rendered)
        let plainText = "📚 Café\nresemble"
        try #require(view.string == plainText)
        let expected = (plainText as NSString).range(of: "resemble")
        let manager = try #require(view.textLayoutManager)
        let word = try #require(manager.textRange(for: expected))
        #expect(manager.utf16Range(for: word) == expected)
        manager.ensureLayoutThrough(word, reason: .jump)
        let rect = try #require(manager.firstSegmentRect(for: word))
        let origin = view.textContainerOrigin
        let y = origin.y + rect.midY
        #expect(view.word(at: NSPoint(x: origin.x + rect.midX, y: y)) == expected)
        #expect(view.word(at: NSPoint(x: origin.x + rect.maxX + 60, y: y)) == nil)
        #expect(view.textLayoutManager === manager)
    }

    @Test @MainActor
    func wordHighlightKeepsItsHeightWhenLineSpacingDoubles() throws {
        let view = TranscriptTextView.TranscriptView(usingTextLayoutManager: true)
        view.frame = CGRect(x: 0, y: 0, width: 450, height: 350)
        let manager = try #require(view.textLayoutManager)
        let storage = try #require(view.textStorage)
        let text = "📚 **Café**\nresemble the waves"
        let range = (MarkdownTextHelper.cleanText(from: text) as NSString).range(of: "resemble")
        var heights: [CGFloat] = []
        for spacing in [1.0, 2.0] {
            storage.setAttributedString(
                MarkdownTextHelper.attributedString(
                    from: text, fontSize: 26, fontDesign: .serif, lineSpacing: spacing, textOpacity: 1))
            let word = try #require(manager.textRange(for: range))
            manager.ensureLayoutThrough(word, reason: .jump)
            let segment = try #require(manager.firstSegmentRect(for: word))
            let path = try #require(manager.highlightPath(for: range, origin: .zero))
            let box = path.boundingBoxOfPath
            heights.append(box.height)
            #expect(box.minX < segment.minX && box.maxX > segment.maxX)
            #expect(abs(box.maxY - segment.maxY) < 3)
            #expect(!path.contains(box.origin))
            #expect(manager.firstSegmentRect(for: word) == segment)
        }
        #expect(abs(heights[0] - heights[1]) < 0.01)
    }

    @Test @MainActor
    func revealingADistantWordScrollsWithoutSwitchingTextEngines() throws {
        let scroll = TranscriptTextView.TranscriptScrollView(frame: CGRect(x: 0, y: 0, width: 400, height: 200))
        let view = TranscriptTextView.TranscriptView(usingTextLayoutManager: true)
        view.frame = CGRect(x: 0, y: 0, width: 400, height: 200)
        view.isVerticallyResizable = true
        view.isHorizontallyResizable = false
        view.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        view.textContainer?.widthTracksTextView = true
        scroll.documentView = view
        let style = NSMutableParagraphStyle()
        style.lineHeightMultiple = 1.8
        let lines = String(repeating: "A short line.\n", count: 80)
        let text = lines + "target\n" + lines
        view.textStorage?.setAttributedString(NSAttributedString(string: text, attributes: [.paragraphStyle: style]))
        let manager = try #require(view.textLayoutManager)
        let range = (text as NSString).range(of: "target")
        scroll.reveal(range, reason: .jump, in: view, animated: false)
        #expect(scroll.contentView.bounds.minY > 0)
        let visible = scroll.contentView.bounds
        let point = CGPoint(x: view.textContainerOrigin.x + 10, y: visible.minY + visible.height / 3 + 8)
        #expect(view.word(at: point) == range)
        #expect(view.textLayoutManager === manager)
    }

    @Test(arguments: [200, 2000])
    @MainActor
    func restoredWordNearEndIsVisibleWithoutPlayback(paragraphs: Int) async throws {
        let frame = CGRect(x: 0, y: 0, width: 390, height: 500)
        let window = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let scroll = TranscriptTextView.TranscriptScrollView(frame: frame)
        window.contentView = scroll
        scroll.hasVerticalScroller = true
        let view = TranscriptTextView.TranscriptView(usingTextLayoutManager: true)
        view.textContainerInset = NSSize(width: 20, height: 12)
        view.isEditable = false
        view.isVerticallyResizable = true
        view.isHorizontallyResizable = false
        view.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        view.autoresizingMask = [.width]
        view.textContainer?.widthTracksTextView = true
        scroll.documentView = view

        // The first screen has shorter paragraphs than the rest of the book.
        let paragraph =
            String(repeating: "The green hills began to resemble the waves on the distant beach. ", count: 5) + "\n"
        let text = String(repeating: "Short.\n", count: 12) + String(repeating: paragraph, count: paragraphs)
        let searchStart = text.utf16.count * 99 / 100
        let range = (text as NSString).range(
            of: "resemble", options: [],
            range: NSRange(location: searchStart, length: text.utf16.count - searchStart))
        let storage = try #require(view.textStorage)
        storage.setAttributedString(
            MarkdownTextHelper.attributedString(
                from: text, fontSize: 20, fontDesign: .serif, lineSpacing: 1.6, textOpacity: 1))
        scroll.pendingReveal = range
        scroll.needsLayout = true
        window.alphaValue = 0
        window.orderBack(nil)
        window.displayIfNeeded()
        let correction = try #require(scroll.correction)
        await correction.value
        window.displayIfNeeded()
        let manager = try #require(view.textLayoutManager)
        let word = try #require(manager.textRange(for: range))
        let rect = try #require(manager.firstSegmentRect(for: word))
        let visible = scroll.contentView.bounds
        let y = rect.minY + view.textContainerOrigin.y - visible.minY
        #expect(abs(y - visible.height / 3) < 1)
    }

    @Test @MainActor
    func paintedTextColorFollowsPlaybackWithoutScrolling() async throws {
        let text = "name\nnatives"
        let frame = CGRect(x: 0, y: 0, width: 380, height: 200)
        let window = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.appearance = NSAppearance(named: .darkAqua)
        window.backgroundColor = .black
        let host = NSHostingView(
            rootView: TranscriptTextView(
                projection: MarkdownProjection.make(body: text), activeRange: (text as NSString).range(of: "name"),
                fontSize: 32,
                lineSpacing: 2, fontDesign: .serif, textOpacity: 0.4, highlightColor: .blue, onWordTapped: { _ in }))
        window.contentView = host
        window.alphaValue = 0
        window.orderBack(nil)

        // Inspect the composited glyphs. Reading rendering attributes alone misses stale layer contents.
        func brightRows() async throws -> [Int] {
            host.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            try await Task.sleep(for: .milliseconds(100))
            let layer = try #require(host.layer)
            let bitmap = try #require(
                CGContext(
                    data: nil, width: 380, height: 200, bitsPerComponent: 8,
                    bytesPerRow: 380 * 4, space: CGColorSpaceCreateDeviceRGB(),
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            bitmap.setFillColor(NSColor.black.cgColor)
            bitmap.fill(frame)
            bitmap.translateBy(x: 0, y: frame.height)
            bitmap.scaleBy(x: 1, y: -1)
            layer.render(in: bitmap)
            let pixels = try #require(bitmap.data).assumingMemoryBound(to: UInt8.self)
            return (0..<200).filter { y in
                (20..<180).contains { x in pixels[(y * 380 + x) * 4] > 220 }
            }
        }
        let first = try await brightRows()
        let lastRow = try #require(first.last)
        host.rootView.activeRange = (text as NSString).range(of: "natives")
        let second = try await brightRows()
        let nextRow = try #require(second.first)
        #expect(lastRow < nextRow)
        host.rootView.highlightedTextOpacity = 0.45
        let dimmed = try await brightRows()
        #expect(dimmed.isEmpty)
        host.rootView.highlightedTextOpacity = 1
        host.rootView.invertHighlightedText = true
        let inverted = try await brightRows()
        #expect(inverted.isEmpty)
        host.rootView.invertHighlightedText = false
        let restored = try await brightRows()
        #expect(restored == second)
        host.rootView.activeRange = nil
        let cleared = try await brightRows()
        #expect(cleared.isEmpty)
    }

    @Test @MainActor
    func notesAreRevealedWithoutASpokenWord() {
        let text = "📚 **Café**\nresemble the waves"
        let clean = MarkdownTextHelper.cleanText(from: text) as NSString
        let first = clean.range(of: "resemble")
        let second = clean.range(of: "waves")
        var view = TranscriptTextView(
            projection: MarkdownProjection.make(body: text), activeRange: nil, noteNavigationID: 1, fontSize: 18,
            lineSpacing: 1.5,
            fontDesign: .standard, fontWeight: .regular, textOpacity: 1, highlightColor: .yellow,
            onWordTapped: { _ in })
        view.noteNavigationRange = first
        let coordinator = TranscriptTextView.Renderer(view)
        let storage = NSTextStorage()
        var revealed: [NSRange] = []

        view.render(in: storage, coordinator: coordinator) { range, _ in revealed.append(range) }
        view.render(in: storage, coordinator: coordinator) { range, _ in revealed.append(range) }
        view.noteNavigationID = 2
        view.noteNavigationRange = second
        view.render(in: storage, coordinator: coordinator) { range, _ in revealed.append(range) }

        #expect(revealed == [first, second])
    }
#endif
