import KoroBindings
import SwiftUI
import Testing

@testable import Koro

#if os(macOS)
/// As in `ReaderScreen`.
private struct Page: View {
    let reader: ReaderTextView
    var barHeight: CGFloat
    var bannerHeight: CGFloat
    var body: some View {
        reader.withPlayer(bannerHeight: bannerHeight) { Color.clear.frame(height: barHeight) }
            .overlay {
                if reader.scroll.isNeeded { ReaderScrollBar(scroll: reader.scroll).padding(.bottom, barHeight) }
            }
    }
}

@MainActor private final class Shown {
    let text: ShownText
    let scroll = ReaderScroll()
    let window = NSWindow(
        contentRect: NSRect(x: 0, y: 0, width: 600, height: 700), styleMask: [.titled], backing: .buffered, defer: false)
    var barHeight: CGFloat = 0
    var bannerHeight: CGFloat = 0
    var read: Int?
    var tapped: [Int] = []
    private var jumps = 0
    private var offset = 0

    init(_ text: ShownText = long()) { self.text = text }

    var view: ReaderTextView.ScrollView {
        func find(_ view: NSView) -> ReaderTextView.ScrollView? {
            view as? ReaderTextView.ScrollView ?? view.subviews.lazy.compactMap(find).first
        }
        return find(window.contentView!)!
    }
    var textView: ReaderTextView.TextView { view.documentView as! ReaderTextView.TextView }

    func open(_ offset: Int) async throws {
        jumps += 1
        self.offset = offset
        try await follow(nil)
    }

    func follow(_ word: NSRange?, isSpoken: Bool = true) async throws {
        let reader = ReaderTextView(
            text: text, notes: [], word: isSpoken ? word : nil, follow: word, jump: .init(number: jumps, offset: offset), scroll: scroll, onTap: { self.tapped.append($0) },
            onRead: { self.read = $0 }, onAddNote: { _ in }, onProbe: { _ in })
        if let host = window.contentView as? NSHostingView<Page> { host.rootView = Page(reader: reader, barHeight: barHeight, bannerHeight: bannerHeight) }
        else { window.contentView = NSHostingView(rootView: Page(reader: reader, barHeight: barHeight, bannerHeight: bannerHeight)) }
        try await settle()
    }

    func settle() async throws {
        window.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(60))
        window.layoutIfNeeded()
    }

    /// Where a character is on the screen, from the top.
    func y(_ offset: Int) throws -> CGFloat {
        let manager = try #require(textView.textLayoutManager)
        let range = try #require(manager.textRange(NSRange(location: offset, length: 1)))
        let line = try #require(manager.firstLine(of: range))
        return line.minY + textView.textContainerOrigin.y - view.contentView.bounds.minY - view.contentInsets.top
    }
}

@MainActor @Test func theTextScrollsBehindThePlayer() async throws {
    let shown = Shown()
    shown.barHeight = 80
    try await shown.open(0)
    #expect(shown.view.contentView.bounds.height == shown.window.contentView!.bounds.height)
    let inset = shown.view.contentInsets.bottom
    #expect(inset >= shown.barHeight)
    for height in [70.0, 0] {
        shown.bannerHeight = height
        try await shown.follow(nil)
        // The background of the player is as high as the inset.
        #expect(abs(shown.view.contentInsets.bottom - inset) < 1)
    }
}

@MainActor @Test func theLastLineScrollsAboveTheNotice() async throws {
    let shown = Shown()
    (shown.barHeight, shown.bannerHeight) = (80, 70)
    let last = shown.text.attributed.length - 1
    try await shown.open(last)
    try await shown.settle()
    shown.textView.scroll(NSPoint(x: 0, y: shown.textView.frame.maxY))
    try await shown.settle()
    let manager = try #require(shown.textView.textLayoutManager)
    let range = try #require(manager.textRange(NSRange(location: last, length: 1)))
    let line = try #require(manager.firstLine(of: range))
    let bottom = try shown.y(last) + line.height
    #expect(bottom <= shown.view.visibleHeight && bottom > shown.view.visibleHeight - 60)
}

@MainActor @Test func theKeyboardLeavesNothingBehindTheNotice() async throws {
    let shown = Shown()
    (shown.barHeight, shown.bannerHeight) = (80, 70)
    let place = shown.text.attributed.length / 2
    try await shown.open(place)
    try await shown.settle()
    let pages: [(Selector, CGFloat)] = [
        (#selector(NSResponder.pageDown), 1), (#selector(NSResponder.scrollPageDown), 1),
        (#selector(NSResponder.pageUp), -1), (#selector(NSResponder.scrollPageUp), -1),
    ]
    for (page, direction) in pages {
        try await shown.open(place)
        let before = try shown.y(place)
        shown.textView.doCommand(by: page)
        try await shown.settle()
        let moved = direction * (before - (try shown.y(place)))
        let height = shown.view.visibleHeight
        #expect(moved > height - 60 && moved < height, "\(page): \(moved) of \(height)")
    }
    try await shown.open(place)
    shown.textView.setSelectedRange(NSRange(location: place, length: 1))
    for _ in 0..<40 { shown.textView.moveDownAndModifySelection(nil) }
    try await Task.sleep(for: .milliseconds(500))
    let end = NSMaxRange(shown.textView.selectedRange()) - 1
    #expect(end > place + 100)
    let manager = try #require(shown.textView.textLayoutManager)
    let range = try #require(manager.textRange(NSRange(location: end, length: 1)))
    let line = try #require(manager.firstLine(of: range))
    let bottom = try shown.y(end) + line.height
    #expect(bottom <= shown.view.visibleHeight + 1, "\(bottom) of \(shown.view.visibleHeight)")
}

@MainActor @Test func aFarPlaceComesToTheReadingLine() async throws {
    let shown = Shown()
    let length = shown.text.attributed.length
    for share in [0.9, 0.3, 0.97, 0.5] {
        let place = Int(Double(length) * share)
        try await shown.open(place)
        let opened = try shown.y(place) - shown.view.readingLine
        #expect(abs(opened) < 1, "\(share)")
        // The lines break elsewhere.
        for width in [420.0, 600] {
            shown.window.setContentSize(NSSize(width: width, height: 700))
            try await shown.settle()
            let resized = try shown.y(place) - shown.view.readingLine
            #expect(abs(resized) < 1, "\(share) at \(width)")
        }
    }
}

@MainActor @Test func theTextDoesNotJumpWhileItIsScrolledUp() async throws {
    let shown = Shown()
    let length = shown.text.attributed.length
    try await shown.open(length * 9 / 10)
    let manager = try #require(shown.textView.textLayoutManager)
    for step in 0..<150 {
        // What is in the middle of the screen goes down by as much as the view is scrolled up.
        let middle = shown.view.contentView.bounds.midY - shown.textView.textContainerOrigin.y
        let offset = try #require(manager.nearestOffset(to: CGPoint(x: 1, y: middle)))
        let before = try shown.y(offset)
        shown.textView.scroll(NSPoint(x: 0, y: shown.view.contentView.bounds.minY - 200))
        shown.window.layoutIfNeeded()
        let moved = try shown.y(offset) - before
        #expect(abs(moved - 200) < 1, "step \(step)")
    }
}

@MainActor @Test func theScrollBarGoesOverTheWholeText() async throws {
    let shown = Shown()
    let length = shown.text.attributed.length
    try await shown.open(0)
    #expect(shown.scroll.isNeeded && shown.scroll.share == 0)
    for share in [1, 0.5, 0.75, 0.1, 0] {
        shown.scroll.go?(share)
        try await shown.settle()
        #expect(abs(shown.scroll.share - share) < 0.002, "\(share) is \(shown.scroll.share)")
        shown.scroll.stop?()
        let read = try #require(shown.read)
        #expect(abs(Double(read) / Double(length) - share) < 0.005, "\(share) reads \(read)")
    }
}

@MainActor @Test func theTextGoesWithTheWord() async throws {
    let shown = Shown()
    let length = shown.text.attributed.length
    try await shown.open(length / 2)
    let state = try #require(shown.textView.state)
    state.hold = .milliseconds(200)
    for offset in [length / 2, length / 2 + 200, length / 2 + 500, length / 10, length * 9 / 10] {
        try await shown.follow(NSRange(location: offset, length: 5))
        try await Task.sleep(for: .milliseconds(700))
        #expect(abs(try shown.y(offset) - shown.view.readingLine) < 1, "\(offset)")
        #expect(shown.read == nil, "to follow is no reading")
    }
}

/// Also when no other word comes. What the user scrolled to is told at once when a button asks for it.
@MainActor @Test func theTextComesBackAfterTheUserScrolled() async throws {
    let shown = Shown()
    let place = shown.text.attributed.length / 2
    try await shown.open(place)
    let state = try #require(shown.textView.state)
    state.hold = .milliseconds(500)
    try await shown.follow(NSRange(location: place, length: 5))
    try await Task.sleep(for: .milliseconds(900))
    // Drive one complete gesture. A synthetic wheel event can scroll again after the manual move.
    NotificationCenter.default.post(name: NSScrollView.willStartLiveScrollNotification, object: shown.view)
    shown.textView.scroll(NSPoint(x: 0, y: shown.view.contentView.bounds.minY + 300))
    NotificationCenter.default.post(name: NSScrollView.didEndLiveScrollNotification, object: shown.view)
    #expect(!state.isBusy())
    #expect(shown.read == nil)
    shown.scroll.tell?()
    let read = try #require(shown.read)
    #expect(read > place)
    try await Task.sleep(for: .milliseconds(100))
    #expect(abs(try shown.y(place) - shown.view.readingLine) > 200, "it waits")
    // Allow the same two backing pixels on Retina and on the 1x CI display.
    let tolerance = 2 / shown.window.backingScaleFactor
    let deadline = ContinuousClock.now + .seconds(5)
    while try abs(shown.y(place) - shown.view.readingLine) >= tolerance, ContinuousClock.now < deadline {
        try await Task.sleep(for: .milliseconds(30))
    }
    let distance = abs(try shown.y(place) - shown.view.readingLine)
    #expect(distance < tolerance, "busy: \(state.isBusy()), scale: \(shown.window.backingScaleFactor)")
}

@MainActor @Test func stylePreviewStaysWithTheHeldTextAsSoundMoves() async throws {
    let shown = Shown(long(80))
    let place = Int(shown.text.source.blocks[20].start)
    try await shown.open(place)
    let state = try #require(shown.textView.state)
    state.touched()
    let spoken = Int(shown.text.source.blocks[60].start)
    try await shown.follow(NSRange(location: spoken, length: 2))
    #expect(shown.scroll.styleSample().hasPrefix("20 "))
    #expect(shown.read == nil)
    try await shown.follow(nil)
}

/// A chapter that waits for its audio can be read meanwhile.
@MainActor @Test func theTextGoesOnlyOnceToAPlaceWithoutAWord() async throws {
    let shown = Shown()
    let place = shown.text.attributed.length / 2
    try await shown.open(0)
    try #require(shown.textView.state).hold = .milliseconds(200)
    try await shown.follow(NSRange(location: place, length: 1), isSpoken: false)
    try await Task.sleep(for: .milliseconds(600))
    #expect(abs(try shown.y(place) - shown.view.readingLine) < 1)
    let wheel = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: -300, wheel2: 0, wheel3: 0)
    shown.textView.scrollWheel(with: try #require(wheel.flatMap(NSEvent.init)))
    shown.textView.scroll(NSPoint(x: 0, y: shown.view.contentView.bounds.minY + 300))
    try await Task.sleep(for: .milliseconds(700))
    #expect(abs(try shown.y(place) - shown.view.readingLine) > 200)
}

@MainActor @Test func aClickOnAWordIsTold() async throws {
    let shown = Shown()
    try await shown.open(0)
    let word = try #require(shown.text.source.text.range(of: "will")).lowerBound.utf16Offset(in: shown.text.source.text) + 1
    let range = try #require(shown.textView.textLayoutManager?.textRange(NSRange(location: word, length: 1)))
    let rect = try #require(shown.textView.textLayoutManager?.firstLine(of: range))
    let origin = shown.textView.textContainerOrigin
    let point = shown.textView.convert(NSPoint(x: rect.midX + origin.x, y: rect.midY + origin.y), to: nil)
    func mouse(_ type: NSEvent.EventType) throws -> NSEvent {
        try #require(
            NSEvent.mouseEvent(
                with: type, location: point, modifierFlags: [], timestamp: 0, windowNumber: shown.window.windowNumber, context: nil,
                eventNumber: 0, clickCount: 1, pressure: 1))
    }
    // The text view waits for the button to be let go.
    NSApp.postEvent(try mouse(.leftMouseUp), atStart: false)
    shown.textView.mouseDown(with: try mouse(.leftMouseDown))
    try await Task.sleep(for: .seconds(NSEvent.doubleClickInterval + 0.2))
    #expect(shown.tapped == [word])
}

@MainActor @Test func theThumbIsDraggedWithTheMouse() async throws {
    let shown = Shown()
    // The bar is there once it appears.
    shown.window.alphaValue = 0
    shown.window.orderFrontRegardless()
    defer { shown.window.orderOut(nil) }
    try await shown.open(0)
    try await shown.settle()
    // Not through the window: one that is not active keeps the first click.
    func mouse(_ type: NSEvent.EventType, _ y: CGFloat) throws -> NSEvent {
        let height = shown.window.contentView!.bounds.height
        let event = NSEvent.mouseEvent(
            with: type, location: NSPoint(x: 590, y: height - y), modifierFlags: [], timestamp: 0,
            windowNumber: shown.window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)
        return try #require(event)
    }
    let content = shown.window.contentView!
    #expect(content.hitTest(NSPoint(x: 590, y: content.bounds.height - 24)) is ReaderTextView.TextView)
    let half = (shown.view.contentView.bounds.height - ReaderScroll.thumb.height) / 2
    shown.textView.mouseDown(with: try mouse(.leftMouseDown, 24))
    shown.textView.mouseDragged(with: try mouse(.leftMouseDragged, 24 + half))
    #expect(shown.scroll.held == 0.5)
    shown.textView.mouseUp(with: try mouse(.leftMouseUp, 24 + half))
    try await shown.settle()
    #expect(shown.scroll.held == nil && abs(shown.scroll.share - 0.5) < 0.002)
    #expect(shown.read != nil)
}

@MainActor @Test func theScrollBarFollowsTheHeightOfThePlayer() async throws {
    let shown = Shown(long(4))
    shown.window.setContentSize(NSSize(width: 600, height: 400))
    shown.barHeight = 60
    try await shown.open(0)
    #expect(!shown.scroll.isNeeded)
    let size = shown.view.contentView.bounds.size
    for (height, isNeeded) in [(250.0, true), (60, false)] {
        shown.barHeight = height
        try await shown.follow(nil)
        try await shown.settle()
        #expect(shown.view.contentView.bounds.size == size)
        let inset = shown.view.contentInsets.bottom
        #expect(abs(inset - height) < 1)
        #expect(shown.scroll.isNeeded == isNeeded)
    }
    #expect(shown.read == nil)
}

@MainActor @Test func theScrollBarFollowsTheHeightOfTheWindow() async throws {
    let shown = Shown(long(4))
    try await shown.open(0)
    #expect(!shown.scroll.isNeeded)
    for (height, isNeeded) in [(150.0, true), (700, false)] {
        shown.window.setContentSize(NSSize(width: 600, height: height))
        try await shown.settle()
        #expect(shown.scroll.isNeeded == isNeeded, "\(height)")
    }
}

/// A text with a bullet before it, so that places on the screen are others, and two notes side by side.
private func linked(wordSpacing: Double = 0) -> ShownText {
    let text = "Read here12 and there."
    func span(_ start: UInt32, _ end: UInt32, _ kind: SpanKind) -> ReadingSpan { ReadingSpan(start: start, end: end, kind: kind) }
    return ShownText(
        ReadingText(
            text: text, blocks: [ReadingBlock(start: 0, end: 22, kind: .paragraph, quotes: 0, lists: 1, marker: .bullet)],
            spans: [span(5, 9, .link), span(9, 10, .noteReference), span(10, 11, .noteReference), span(12, 21, .link)],
            chapters: [
                ReadingChapter(entry: "a", title: "a", start: 0, end: 22, firstBlock: 0, text: TextIdentity(version: 1, hash: "a"))
            ]),
        images: [:], style: ReaderStyle(wordSpacing: wordSpacing))
}

@MainActor @Test func linksAreLinksToTheSystem() async throws {
    let shown = Shown(linked())
    try await shown.open(0)
    let view = shown.textView
    let whole = NSRange(location: 0, length: view.accessibilityNumberOfCharacters())
    let text = try #require(view.accessibilityAttributedString(for: whole))
    var links: [(String, Any)] = []
    text.enumerateAttribute(.accessibilityLink, in: whole) { value, range, _ in
        if let value { links.append(((text.string as NSString).substring(with: range), value)) }
    }
    #expect(links.map(\.0) == ["here", "1", "2", "and there"])
    // As VoiceOver presses it.
    #expect(AXUIElementPerformAction(links[2].1 as! AXUIElement, kAXPressAction as CFString) == .success)
    #expect(shown.tapped == [10])
}

@MainActor @Test func linksAreReachedWithTheKeyboard() async throws {
    let shown = Shown(linked(wordSpacing: 10))
    try await shown.open(0)
    let view = shown.textView
    let string = view.string as NSString
    #expect(shown.window.makeFirstResponder(view))
    func press(_ key: String, _ code: UInt16, shift: Bool = false) {
        shown.window.sendEvent(
            NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: shift ? .shift : [], timestamp: 0,
                windowNumber: shown.window.windowNumber, context: nil, characters: key, charactersIgnoringModifiers: key,
                isARepeat: false, keyCode: code)!)
    }
    var selected: String { string.substring(with: view.selectedRange()) }
    var found: [String] = []
    for _ in 0..<4 {
        press("\t", 48)
        found.append(selected)
    }
    #expect(found == ["here", "1", "2", "and there"])
    press("\u{19}", 48, shift: true)
    #expect(selected == "2")
    #expect(shown.tapped.isEmpty)
    press("\r", 36)
    #expect(shown.tapped == [10])
    #expect(shown.window.firstResponder === view)
    view.setSelectedRange(string.range(of: "2"))
    press("\t", 48)
    #expect(selected == "and there")
    press("\r", 36)
    #expect(shown.tapped == [10, 12])
    // Without another link the focus goes on.
    view.setSelectedRange(string.range(of: "and there"))
    press("\t", 48)
    #expect(shown.tapped == [10, 12])
    #expect(selected == "and there")
}

@MainActor @Test func theAddressesOfLinksAreNotCopied() async throws {
    let shown = Shown(linked())
    try await shown.open(0)
    let view = shown.textView
    let board = NSPasteboard(name: .init("KoroTests-\(UUID().uuidString)"))
    defer { board.releaseGlobally() }
    view.setSelectedRange(NSRange(location: 0, length: (view.string as NSString).length))
    #expect(view.writeSelection(to: board, types: view.writablePasteboardTypes))
    #expect(board.string(forType: .string)?.contains("Read here12 and there.") == true)
    let rich = try #require(board.data(forType: .rtf).flatMap { NSAttributedString(rtf: $0, documentAttributes: nil) })
    #expect(rich.string.contains("here"))
    var links = 0
    rich.enumerateAttribute(.link, in: NSRange(location: 0, length: rich.length)) { link, _, _ in if link != nil { links += 1 } }
    #expect(links == 0)
    for type in board.types ?? [] {
        #expect(board.data(forType: type)?.range(of: Data("koro-link".utf8)) == nil, "\(type.rawValue)")
    }
}
#endif
