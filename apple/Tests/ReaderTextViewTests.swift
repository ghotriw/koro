import KoroBindings
import SwiftUI
import Testing

@testable import Koro

/// A long text whose paragraphs have very different heights, so that the guessed ones are wrong.
private func long(_ paragraphs: Int = 6000) -> ShownText {
    var text = ""
    var blocks: [ReadingBlock] = []
    for number in 0..<paragraphs {
        if number > 0 { text += "\n" }
        let start = UInt32(text.utf16.count)
        // Most are short. Some are higher than the screen, and of wide letters: higher than their length lets expect.
        let isHigh = number % 20 == 19
        text += "\(number)" + String(repeating: isHigh ? " WWWW" : " will", count: isHigh ? 600 : number * 7 % 60 + 1)
        blocks.append(
            ReadingBlock(
                start: start, end: UInt32(text.utf16.count), kind: number % 50 == 0 ? .heading(level: 1) : .paragraph, quotes: 0,
                lists: 0, marker: .none))
    }
    let chapter = ReadingChapter(
        entry: "a", title: "a", start: 0, end: UInt32(text.utf16.count), firstBlock: 0, text: TextIdentity(version: 1, hash: "a"))
    let source = ReadingText(text: text, blocks: blocks, spans: [], chapters: [chapter])
    return ShownText(source, images: [:], style: ReaderStyle())
}

/// As in `ReaderScreen`.
private struct Page: View {
    let reader: ReaderTextView
    var body: some View { reader.overlay { if reader.scroll.isNeeded { ReaderScrollBar(scroll: reader.scroll) } } }
}

@MainActor private final class Shown {
    let text: ShownText
    let scroll = ReaderScroll()
    let window = NSWindow(
        contentRect: NSRect(x: 0, y: 0, width: 600, height: 700), styleMask: [.titled], backing: .buffered, defer: false)
    var read: Int?
    private var jumps = 0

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
        let reader = ReaderTextView(
            text: text, notes: [], jump: .init(number: jumps, offset: offset), scroll: scroll, onTap: { _ in },
            onRead: { self.read = $0 }, onAddNote: { _ in }, onProbe: { _ in })
        if let host = window.contentView as? NSHostingView<Page> { host.rootView = Page(reader: reader) }
        else { window.contentView = NSHostingView(rootView: Page(reader: reader)) }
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
