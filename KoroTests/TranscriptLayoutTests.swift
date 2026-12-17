#if os(macOS)
    import AppKit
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
        manager.ensureLayoutThrough(word)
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
            manager.ensureLayoutThrough(word)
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
        scroll.reveal(range, in: view, animated: false)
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
#endif
