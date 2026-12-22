import SwiftUI

/// The folders, entries and notes that screens show. A sync can run while one is open, and a view that reads a model
/// deleted under it traps: a deletion made on another device waits until the screen is closed.
final class ItemsInUse {
    static let shared = ItemsInUse()

    private var counts: [UUID: Int] = [:]
    /// A merge left something undeleted because it was in use.
    private var isHoldingBack = false
    /// Told when what was held back may be deleted now.
    var didRelease: (() -> Void)?

    /// Whether one of `ids` is in use. A merge that is told so leaves the item for a later run.
    func holdBack(_ ids: some Sequence<UUID>) -> Bool {
        guard ids.contains(where: { counts[$0] != nil }) else { return false }
        isHoldingBack = true
        return true
    }

    /// Keeps the items for as long as it lives.
    final class Hold {
        private let items: ItemsInUse
        private let ids: [UUID]

        init(_ ids: [UUID], in items: ItemsInUse = .shared) {
            self.items = items
            self.ids = ids
            for id in ids { items.counts[id, default: 0] += 1 }
        }

        isolated deinit { items.release(ids) }
    }

    private func release(_ ids: [UUID]) {
        for id in ids {
            guard let count = counts[id] else { continue }
            counts[id] = count > 1 ? count - 1 : nil
        }
        guard isHoldingBack else { return }
        isHoldingBack = false
        didRelease?()
    }
}

private struct KeepsItems: ViewModifier {
    let ids: [UUID]
    // The view's own state, not its appearance: a screen covered by the next one still reads its model.
    @State private var hold: ItemsInUse.Hold?

    func body(content: Content) -> some View {
        content.onChange(of: ids, initial: true) { hold = ItemsInUse.Hold(ids) }
    }
}

extension View {
    /// A sync does not delete these items while the view exists.
    func keepsInLibrary(_ ids: [UUID]) -> some View { modifier(KeepsItems(ids: ids)) }
}
