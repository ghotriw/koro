@testable import KoroLibrary

#if os(macOS)
    import AppKit
    import BookImport
    import SwiftUI
    import Testing

    @testable import Koro

    /// The reader's bar sizes to its content when no audio is attached. The text must still fill the window.
    @MainActor
    @Test func aNarrowReaderBarDoesNotNarrowTheText() async throws {
        let text = String(repeating: "A long paragraph of words that must wrap over the window width. ", count: 20)
        let transcript = TranscriptTextView(
            projection: TextProjection.plain(text), fontSize: 20, lineSpacing: 1.2, fontDesign: .standard,
            textOpacity: 1, highlightColor: .yellow, onWordTapped: { _ in })
        let host = NSHostingView(
            rootView: transcript.withReaderBar { Button("bar") {}.fixedSize().frame(width: 52, height: 52) }
                .ignoresSafeArea())
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 800, height: 600), styleMask: [.titled, .resizable],
            backing: .buffered,
            defer: false)
        window.contentView = host
        host.frame = NSRect(x: 0, y: 0, width: 800, height: 600)
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(300))
        host.layoutSubtreeIfNeeded()
        func textView(in view: NSView) -> NSTextView? {
            if let found = view as? NSTextView { return found }
            for child in view.subviews { if let found = textView(in: child) { return found } }
            return nil
        }
        let view = try #require(textView(in: host))
        let scroll = try #require(view.enclosingScrollView)
        #expect(scroll.frame.width == 800)
        // Without a trackpad, as on CI, the scroller is always there and takes a part of the width.
        #expect(view.frame.width == scroll.contentView.bounds.width)
        #expect((view.textContainer?.size.width ?? 0) > 700)
    }
#endif
