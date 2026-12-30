import SwiftUI

/// Where the screen is in a text, for the scroll bar. The one of the system goes by the height of the text, which is mostly
/// guessed: it would jump. This one goes by the characters.
///
/// The bar is only drawn over the text. The text view takes the touches and clicks on its thumb, so that a flick or the
/// wheel over the thumb still scrolls.
@Observable
final class ReaderScroll {
    /// From 0, the start is on the screen, to 1, the end is.
    private(set) var share = 0.0
    /// Where the user holds the thumb.
    private(set) var held: Double?
    /// The text does not fit on the screen.
    private(set) var isNeeded = false
    fileprivate(set) var isShown = false
    /// Set by the text view: goes to a share of the text.
    @ObservationIgnored var go: ((Double) -> Void)?
    /// Set by the text view: tells the place the user has scrolled to, without waiting for the text to be still.
    @ObservationIgnored var tell: (() -> Void)?
    /// The text view can stay at a different place while the sound goes on.
    @ObservationIgnored var displayedSample: (() -> String?)?

    func styleSample() -> String {
        tell?()
        return displayedSample?() ?? "Aa"
    }

    /// Set by the text view: the user let the bar go.
    @ObservationIgnored var stop: (() -> Void)?

    /// The characters on the screen, of all.
    @ObservationIgnored private var visible = 0..<0
    @ObservationIgnored private var length = 0
    /// Where the thumb was taken, and what it showed.
    @ObservationIgnored private var grip = (y: CGFloat(0), share: 0.0)

    static let thumb = CGSize(width: 28, height: 48)

    func shows(_ visible: Range<Int>, of length: Int) {
        self.visible = visible
        self.length = length
        let hidden = length - visible.count
        let now = hidden > 0 ? min(1, max(0, Double(visible.lowerBound) / Double(hidden))) : 0
        if now != share { share = now }
        if isNeeded != (hidden > 0) { isNeeded = hidden > 0 }
    }

    /// The character at the top of the screen for a share.
    func offset(at share: Double) -> Int {
        share >= 1 ? max(0, length - 1) : Int(share * Double(max(0, length - visible.count)))
    }

    /// The height of the thumb in an area the bars leave free.
    func thumbY(in height: CGFloat) -> CGFloat { (held ?? share) * track(height) }

    private func track(_ height: CGFloat) -> CGFloat { max(1, height - Self.thumb.height) }

    /// Whether a point, from the top left of the area, is on the thumb.
    func isThumb(_ point: CGPoint, in area: CGSize) -> Bool {
        let top = thumbY(in: area.height)
        return isNeeded && isShown && point.x <= area.width && point.x >= area.width - Self.thumb.width
            && point.y >= top && point.y <= top + Self.thumb.height
    }

    func grab(at y: CGFloat) {
        grip = (y, share)
        held = share
    }

    func drag(to y: CGFloat, in height: CGFloat) {
        let share = min(1, max(0, grip.share + (y - grip.y) / track(height)))
        guard held != nil, share != held else { return }
        held = share
        go?(share)
    }

    /// Also when the system took the touch away: the text stays where it is.
    func release() {
        guard held != nil else { return }
        held = nil
        stop?()
    }
}

struct ReaderScrollBar: View {
    let scroll: ReaderScroll
    @Environment(\.accessibilityVoiceOverEnabled) private var hasVoiceOver
    @Environment(\.accessibilitySwitchControlEnabled) private var hasSwitchControl

    /// On a phone it is there while the text moves, and a tap at the edge is for the text. What is not shown VoiceOver
    /// does not find.
    private var stays: Bool {
        #if os(macOS)
            true
        #else
            hasVoiceOver || hasSwitchControl || ReaderTextView.isTested
        #endif
    }

    var body: some View {
        GeometryReader { area in
            Capsule()
                .fill(.secondary)
                .frame(width: scroll.held == nil ? 5 : 8)
                .padding(.trailing, 3)
                .frame(width: ReaderScroll.thumb.width, height: ReaderScroll.thumb.height, alignment: .trailing)
                .accessibilityElement()
                .accessibilityLabel("Place in the Text")
                .accessibilityValue(scroll.share.formatted(.percent.precision(.fractionLength(0))))
                .accessibilityAdjustableAction { direction in
                    scroll.go?(min(1, max(0, scroll.share + (direction == .increment ? 0.05 : -0.05))))
                    scroll.stop?()
                }
                .offset(y: scroll.thumbY(in: area.size.height))
                .frame(maxWidth: .infinity, alignment: .trailing)
        }
        .opacity(scroll.isShown ? 1 : 0)
        .allowsHitTesting(false)
        .animation(.easeOut(duration: 0.2), value: scroll.isShown)
        .task(id: Moment(share: scroll.share, isHeld: scroll.held != nil, stays: stays)) {
            scroll.isShown = true
            guard !stays, scroll.held == nil else { return }
            try? await Task.sleep(for: .seconds(1.5))
            if !Task.isCancelled { scroll.isShown = false }
        }
    }

    private struct Moment: Equatable {
        var share: Double
        var isHeld: Bool
        var stays: Bool
    }
}
