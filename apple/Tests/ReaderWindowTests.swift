import KoroBindings
import SwiftUI
import Testing

@testable import Koro

/// A long text whose paragraphs have very different heights, so that the guessed ones are wrong.
func long(_ paragraphs: Int = 6000) -> ShownText {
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

/// Shows all of a short text.
private final class Viewport: NSObject, NSTextViewportLayoutControllerDelegate {
    func viewportBounds(for controller: NSTextViewportLayoutController) -> CGRect {
        CGRect(x: 0, y: 0, width: 350, height: 1000)
    }
    func textViewportLayoutController(
        _ controller: NSTextViewportLayoutController, configureRenderingSurfaceFor fragment: NSTextLayoutFragment
    ) {}
}

/// Beside a centered line TextKit names no character, and the lower edge of the screen comes to every line.
@MainActor @Test func theScreenCanEndAtASceneBreak() throws {
    func block(_ start: UInt32, _ end: UInt32, _ kind: ReadingBlockKind) -> ReadingBlock {
        ReadingBlock(start: start, end: end, kind: kind, quotes: 0, lists: 0, marker: .none)
    }
    let chapter = ReadingChapter(
        entry: "a", title: "a", start: 0, end: 12, firstBlock: 0, text: TextIdentity(version: 1, hash: "a"))
    let source = ReadingText(
        text: "Before\nAfter", blocks: [block(0, 6, .paragraph), block(6, 6, .sceneBreak), block(7, 12, .paragraph)],
        spans: [], chapters: [chapter])
    let shown = ShownText(source, images: [:], style: ReaderStyle()).attributed
    let mark = (shown.string as NSString).range(of: "* * *")

    let content = NSTextContentStorage()
    let manager = NSTextLayoutManager()
    let container = NSTextContainer(size: CGSize(width: 350, height: 0))
    content.addTextLayoutManager(manager)
    manager.textContainer = container
    try #require(content.textStorage).setAttributedString(shown)
    let viewport = Viewport()
    manager.textViewportLayoutController.delegate = viewport
    manager.ensureLayout(for: manager.documentRange)
    manager.textViewportLayoutController.layoutViewport()
    let line = try #require(manager.textRange(mark).flatMap(manager.firstLine))

    func offset(_ x: CGFloat) -> Int? { manager.nearestOffset(to: CGPoint(x: x, y: line.midY)) }
    let end = try #require(offset(.greatestFiniteMagnitude))
    #expect(end >= NSMaxRange(mark) && end <= NSMaxRange(mark) + 1)
    #expect(offset(-.greatestFiniteMagnitude) == mark.location)
    #expect(offset(1) == mark.location)
}

@Test func aWindowHoldsWholeParagraphsAroundAPlace() throws {
    // Of 10 characters each, with the line break.
    let text = String(repeating: "123456789\n", count: 100) as NSString
    let window = TextWindow(around: 505, reach: 100, in: text)
    #expect(window.range == 400..<610)
    #expect(window.shown(5) == 405)
    #expect(window.stored(NSRange(location: 405, length: 3)) == NSRange(location: 5, length: 3))
    // Only what is there of a range that goes over the edge.
    #expect(window.stored(NSRange(location: 390, length: 20)) == NSRange(location: 0, length: 10))
    #expect(window.stored(NSRange(location: 605, length: 20)) == NSRange(location: 205, length: 5))
    #expect(window.stored(NSRange(location: 610, length: 5)) == nil)
    #expect(window.stored(NSRange(location: 390, length: 10)) == nil)

    #expect(window.holds(450, margin: 50) && window.holds(560, margin: 50))
    #expect(!window.holds(449, margin: 50) && !window.holds(561, margin: 50))
}

@Test func aWindowEndsWithTheText() throws {
    let text = String(repeating: "123456789\n", count: 99) + "end" as NSString
    let start = TextWindow(around: 0, reach: 100, in: text), end = TextWindow(around: 992, reach: 100, in: text)
    #expect(start.range == 0..<110)
    #expect(end.range == 890..<993)
    // There is no more on that side.
    #expect(start.holds(0, margin: 50) && end.holds(992, margin: 50))
    #expect(!start.holds(100, margin: 50) && !end.holds(900, margin: 50))
    // A short text, and the Mac, have all of it.
    #expect(TextWindow(around: 5, reach: 500, in: text).range == 0..<993)
    #expect(TextWindow(around: 5, reach: nil, in: text).range == 0..<993)
    #expect(TextWindow(around: 0, reach: 100, in: "").range.isEmpty)
}

@MainActor @Test func aNoteChangesOnlyItsOwnWords() {
    let text = long(200)
    // All of it on the main thread, also the notification.
    nonisolated(unsafe) let storage = NSTextStorage()
    let first = NSRange(location: 10, length: 20), shared = NSRange(location: 25, length: 10), last = NSRange(location: 9000, length: 20)
    func reader(_ notes: [NSRange]) -> ReaderTextView {
        ReaderTextView(
            text: text, notes: notes, jump: .init(), scroll: ReaderScroll(), onTap: { _ in }, onRead: { _ in }, onAddNote: { _ in },
            onProbe: { _ in })
    }
    let state = ReaderTextView.State(reader([first]))
    _ = reader([first]).update(storage, state)
    var edited: [NSRange] = []
    let watch = NotificationCenter.default.addObserver(
        forName: NSTextStorage.didProcessEditingNotification, object: storage, queue: nil
    ) { _ in MainActor.assumeIsolated { edited.append(storage.editedRange) } }
    defer { NotificationCenter.default.removeObserver(watch) }
    func underlined(_ offset: Int) -> Bool { storage.attribute(.underlineStyle, at: offset, effectiveRange: nil) != nil }

    state.isLaidOut = true
    #expect(reader([first, shared, last]).update(storage, state) == nil)
    #expect(edited.allSatisfy { $0.length < 100 } && !edited.isEmpty)
    #expect(!state.isLaidOut && underlined(9010) && underlined(30))
    // Words of two notes stay underlined when one of them goes.
    _ = reader([shared, last]).update(storage, state)
    #expect(!underlined(12) && underlined(27) && underlined(9010))
}

#if os(iOS)
    /// A reader in a window of the simulator, scrolled as a key or VoiceOver does: without a finger.
    @MainActor private final class Shown {
        let text: ShownText
        let scroll = ReaderScroll()
        let window: UIWindow
        private let host: UIHostingController<ReaderTextView>
        private var jump = ReaderTextView.Jump()
        var read: Int?

        init(_ text: ShownText = long()) throws {
            self.text = text
            let scene = try #require(UIApplication.shared.connectedScenes.lazy.compactMap { $0 as? UIWindowScene }.first)
            window = UIWindow(windowScene: scene)
            host = UIHostingController(
                rootView: ReaderTextView(
                    text: text, notes: [], jump: .init(), scroll: scroll, onTap: { _ in }, onRead: { _ in }, onAddNote: { _ in },
                    onProbe: { _ in }))
            window.rootViewController = host
            window.isHidden = false
        }

        var view: ReaderTextView.TextView {
            func find(_ view: UIView) -> ReaderTextView.TextView? {
                view as? ReaderTextView.TextView ?? view.subviews.lazy.compactMap(find).first
            }
            return find(window)!
        }
        var coordinator: ReaderTextView.Coordinator { view.delegate as! ReaderTextView.Coordinator }
        var state: ReaderTextView.State { coordinator.state }

        func open(_ offset: Int) async throws {
            jump = .init(number: jump.number + 1, offset: offset)
            try await note([])
            // The place is held for a second.
            try await Task.sleep(for: .milliseconds(1100))
        }

        func note(_ notes: [NSRange], follow: NSRange? = nil) async throws {
            host.rootView = ReaderTextView(
                text: text, notes: notes, word: follow, follow: follow, jump: jump, scroll: scroll, onTap: { _ in }, onRead: { [weak self] in self?.read = $0 },
                onAddNote: { _ in }, onProbe: { _ in })
            try await Task.sleep(for: .milliseconds(100))
            window.layoutIfNeeded()
        }

        /// Until less than 20,000 units are left. Says what is at the reading line then.
        func scrollToTheEdge(_ direction: CGFloat) throws -> Int {
            let window = state.window
            while let line = coordinator.line(in: view), window.holds(line.place, margin: 20_000) {
                view.contentOffset.y += direction * 600
                view.layoutIfNeeded()
            }
            return try #require(coordinator.line(in: view)).place
        }

        /// Every paragraph comes right after the one before it, from the top of the view to the end of what it scrolls over.
        func checkHeights(_ comment: Comment, at location: SourceLocation = #_sourceLocation) {
            var bottom: CGFloat = 0, wrong = 0
            view.textLayoutManager?.enumerateTextLayoutFragments(from: nil, options: []) { fragment in
                if abs(fragment.layoutFragmentFrame.minY - bottom) > 1 { wrong += 1 }
                bottom = fragment.layoutFragmentFrame.maxY
                return true
            }
            #expect(wrong == 0, comment, sourceLocation: location)
            #expect(abs(bottom - view.contentSize.height) < 60, comment, sourceLocation: location)
            #expect(bottom > 50_000, comment, sourceLocation: location)
        }

        /// Scrolls back over a few screens, as a finger does: the text moves by as much.
        func checkTheWayBack(_ comment: Comment, at location: SourceLocation = #_sourceLocation) throws {
            for step in 0..<60 {
                let place = try #require(coordinator.line(in: view)).place
                let before = try y(place), offset = view.contentOffset.y
                view.contentOffset.y -= 50
                view.layoutIfNeeded()
                let moved = try y(place) - before
                guard abs(moved - 50) < 1, abs(view.contentOffset.y - offset + 50) < 1 else {
                    Issue.record("step \(step): \(moved)", sourceLocation: location)
                    return
                }
            }
            checkHeights(comment, at: location)
        }

        /// How far a place is from the top of the view.
        func y(_ place: Int) throws -> CGFloat {
            let manager = try #require(view.textLayoutManager)
            let stored = try #require(state.window.stored(NSRange(location: place, length: 1)))
            let range = try #require(manager.textRange(stored))
            let line = try #require(manager.firstLine(of: range))
            return line.minY - view.contentOffset.y
        }
    }

    @MainActor @Suite(.serialized) struct WindowOnTheScreen {
        @Test func theNextWindowComesWithoutAFinger() async throws {
            let shown = try Shown()
            try await shown.open(shown.text.attributed.length / 2)
            for direction in [-1.0, 1] {
                let before = shown.state.window
                let place = try shown.scrollToTheEdge(direction)
                let y = try shown.y(place)
                try await Task.sleep(for: .milliseconds(700))
                #expect(shown.state.window != before && shown.state.window.holds(place, margin: 50_000) && shown.state.isLaidOut)
                #expect(try abs(shown.y(place) - y) < 1)
                #expect(shown.coordinator.line(in: shown.view)?.place == place)
                shown.checkHeights("the next window")
            }
        }

        @Test func theNextWindowComesOnceNothingIsSelected() async throws {
            let shown = try Shown()
            try await shown.open(shown.text.attributed.length / 2)
            let before = shown.state.window
            let place = try shown.scrollToTheEdge(-1)
            let stored = try #require(before.stored(NSRange(location: place, length: 10)))
            shown.view.selectedRange = stored
            try await Task.sleep(for: .milliseconds(700))
            #expect(shown.state.window == before && shown.view.selectedRange == stored)
            shown.view.selectedTextRange = nil
            try await Task.sleep(for: .milliseconds(400))
            #expect(shown.state.window != before && shown.state.window.holds(place, margin: 50_000))
        }

        @Test func aScrollWithoutAFingerIsReading() async throws {
            let shown = try Shown()
            try await shown.open(shown.text.attributed.length / 2)
            #expect(shown.read == nil, "only opened")
            var place = 0
            // Far enough for the place that was opened to be in the view no more.
            for _ in 0..<3 {
                place = try shown.scrollToTheEdge(-1)
                try await Task.sleep(for: .milliseconds(700))
                #expect(shown.read.map { abs($0 - place) < 5 } == true, "\(String(describing: shown.read)) is not \(place)")
            }
            #expect(!shown.state.window.holds(shown.text.attributed.length / 2, margin: 0))
            // The lines break elsewhere: the same words stay at the reading line.
            shown.read = nil
            shown.window.frame.size.width -= 90
            try await Task.sleep(for: .milliseconds(1500))
            let line = try #require(shown.coordinator.line(in: shown.view)).place
            #expect((place - 60...place).contains(line), "\(line) is not at \(place)")
            #expect(shown.read == nil && shown.state.isLaidOut)
            try shown.checkTheWayBack("another width")
        }

        @Test func theFirstLineStaysBelowTheToolbar() async throws {
            let shown = try Shown()
            try await shown.open(0)
            for top in [120.0, 80] {
                shown.view.readerInsets = EdgeInsets(top: top, leading: 0, bottom: 100, trailing: 0)
                shown.view.layoutIfNeeded()
                #expect(try shown.y(0) >= top - 0.5)
                #expect(abs(shown.view.contentOffset.y + shown.view.adjustedContentInset.top) < 0.5)
            }
            #expect(shown.read == nil)
        }

        @Test func theScrollBarFollowsTheHeightOfThePlayer() async throws {
            let shown = try Shown(long(4))
            try await shown.open(0)
            let view = shown.view
            let bounds = view.bounds
            #expect(!shown.scroll.isNeeded)
            for (bottom, needed) in [(bounds.height - 120, true), (80, false)] {
                view.readerInsets = EdgeInsets(top: 0, leading: 0, bottom: bottom, trailing: 0)
                view.layoutIfNeeded()
                try await Task.sleep(for: .milliseconds(400))
                #expect(view.bounds == bounds)
                #expect(shown.scroll.isNeeded == needed)
                #expect(shown.read == nil)
            }
        }

        @Test func theBarsDoNotHideAScroll() async throws {
            let shown = try Shown()
            try await shown.open(shown.text.attributed.length / 2)
            for height in [0.0, 40, 90] {
                shown.read = nil
                // As when a bar comes: the text moves along with it, or stays.
                shown.view.contentInset.top = height
                if height == 40 { shown.view.contentOffset.y -= 10 }
                try await Task.sleep(for: .milliseconds(500))
                if height > 0 { #expect(shown.read == nil, "the bar of \(height)") }
                // One step, not animated.
                shown.view.contentOffset.y -= 300
                try await Task.sleep(for: .milliseconds(500))
                let place = try #require(shown.coordinator.line(in: shown.view)).place
                #expect(shown.read.map { abs($0 - place) < 5 } == true, "\(height): \(String(describing: shown.read)), \(place)")
            }
        }

        @Test func aReaderIsLetGo() async throws {
            weak var gone: Shown?
            do {
                let shown = try Shown()
                try await shown.open(100)
                gone = shown
            }
            #expect(gone == nil)
        }

        @Test func aNoteDoesNotMoveTheText() async throws {
            let shown = try Shown()
            let place = shown.text.attributed.length / 2
            try await shown.open(place)
            // Far above the screen, in the window.
            let above = NSRange(location: shown.state.window.range.lowerBound + 100, length: 20)
            for notes in [[above], [above, NSRange(location: place + 50_000, length: 20)], []] {
                let y = try shown.y(place), line = shown.coordinator.line(in: shown.view)?.place
                try await shown.note(notes)
                #expect(shown.coordinator.line(in: shown.view)?.place == line)
                #expect(try abs(shown.y(place) - y) < 1, "\(notes)")
                #expect(shown.state.isLaidOut)
                shown.checkHeights("\(notes)")
            }
        }

        /// Near or far, and in a part of the text that is not in the view.
        @Test func theTextGoesWithTheWord() async throws {
            let shown = try Shown()
            let length = shown.text.attributed.length
            let place = length / 2
            try await shown.open(place)
            shown.state.hold = .milliseconds(300)
            for offset in [place, place + 300, place + 700, place + 40_000, length / 10] {
                let word = NSRange(location: offset, length: 5)
                try await shown.note([], follow: word)
                try await Task.sleep(for: .milliseconds(900))
                let line = try #require(shown.coordinator.line(in: shown.view))
                #expect(abs(try shown.y(offset) - line.height) < 60, "\(offset)")
                #expect(shown.state.storedWord.map(shown.state.window.shown) == word)
                #expect(shown.read == nil, "to follow is no reading")
            }
        }

        @Test func theTextComesBackAfterTheUserScrolled() async throws {
            let shown = try Shown()
            let place = shown.text.attributed.length / 2
            try await shown.open(place)
            shown.state.hold = .milliseconds(600)
            let word = NSRange(location: place, length: 5)
            try await shown.note([], follow: word)
            try await Task.sleep(for: .milliseconds(900))
            let before = try shown.y(place)
            shown.coordinator.scrollViewWillBeginDragging(shown.view)
            shown.view.contentOffset.y += 300
            try await Task.sleep(for: .milliseconds(200))
            #expect(abs(try shown.y(place) - before + 300) < 1, "it waits")
            try await Task.sleep(for: .milliseconds(1200))
            #expect(abs(try shown.y(place) - before) < 1)
        }

        @Test func theTextAboveANoteStays() async throws {
            let shown = try Shown()
            let place = shown.text.attributed.length / 2
            try await shown.open(place)
            shown.checkHeights("opened")
            try await shown.note([NSRange(location: place, length: 20)])
            // Until the note is far below the screen.
            try shown.checkTheWayBack("with a note")
        }

        @Test func theWholeWindowWaitsUntilTheThumbIsLetGo() async throws {
            let shown = try Shown()
            try await shown.open(0)
            shown.scroll.grab(at: 0)
            shown.scroll.go?(0.6)
            shown.scroll.stop?()
            try await Task.sleep(for: .milliseconds(400))
            #expect(shown.state.window.range.count < 30_000, "still held")
            // Nothing asks for it again: it has waited.
            shown.scroll.stop = nil
            shown.scroll.release()
            try await Task.sleep(for: .milliseconds(400))
            #expect(shown.state.window.range.count > 100_000 && shown.state.isLaidOut)
            shown.checkHeights("after the thumb")
        }
    }
#endif
