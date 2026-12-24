import KoroLibrary
import SwiftUI

private struct KeepsItems: ViewModifier {
    let ids: [UUID]
    @Environment(ItemsInUse.self) private var items
    // The view's own state, not its appearance: a screen covered by the next one still reads its model.
    @State private var hold: ItemsInUse.Hold?

    func body(content: Content) -> some View {
        content.onChange(of: ids, initial: true) { hold = ItemsInUse.Hold(ids, in: items) }
    }
}

extension View {
    /// A sync does not delete these items while the view exists.
    func keepsInLibrary(_ ids: [UUID]) -> some View { modifier(KeepsItems(ids: ids)) }
}
