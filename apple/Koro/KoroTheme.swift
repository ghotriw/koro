import SwiftUI

nonisolated enum KoroTheme {
    static let page = color(0xF2F2EF, dark: 0x2B2B2B)
    static let card = color(0xFFFFFF, dark: 0x373737)
    static let ink = color(0x2B2B2B, dark: 0xF1EFE9)
    static let buttonFill = color(0x008568, dark: 0x00755C)
    static let link = color(0x00755C, dark: 0x42CDA8)
    static let spoken = color(0x9ADBC6, dark: 0x236F5A)

    private static func color(_ light: Int, dark: Int) -> PlatformColor {
        @Sendable func rgb(_ value: Int) -> PlatformColor {
            PlatformColor(
                red: CGFloat(value >> 16) / 255, green: CGFloat((value >> 8) & 255) / 255,
                blue: CGFloat(value & 255) / 255, alpha: 1)
        }
        return dynamic { rgb($0 ? dark : light) }
    }

    static func dynamic(_ resolve: @escaping @Sendable (Bool) -> PlatformColor) -> PlatformColor {
        #if os(macOS)
            return NSColor(name: nil) { appearance in
                resolve(appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua)
            }
        #else
            return UIColor { resolve($0.userInterfaceStyle == .dark) }
        #endif
    }
}

extension Color {
    static let koroAccent = Color(.sRGB, red: 0, green: 157 / 255, blue: 123 / 255)
}

extension View {
    // Apply to the content inside navigation, so the toolbar keeps its native tint.
    func koroControls() -> some View {
        tint(Color.koroAccent)
    }

    func koroActionText() -> some View {
        tint(Color(KoroTheme.link))
    }

    func koroPage(_ enabled: Bool = true) -> some View {
        scrollContentBackground(enabled ? .hidden : .automatic).background(enabled ? Color(KoroTheme.page) : .clear)
    }

    func koroRow(_ enabled: Bool = true) -> some View {
        listRowBackground(enabled ? Color(KoroTheme.card) : nil)
    }
}
