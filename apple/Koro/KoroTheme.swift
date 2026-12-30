import SwiftUI

#if os(iOS)
    nonisolated enum KoroTheme {
        static let page = color(0xF2F2EF, dark: 0x2B2B2B)
        static let card = color(0xFFFFFF, dark: 0x373737)
        static let ink = color(0x2B2B2B, dark: 0xF1EFE9)
        static let buttonFill = color(0x008568, dark: 0x00755C)
        static let link = color(0x00755C, dark: 0x42CDA8)
        static let spoken = color(0x9ADBC6, dark: 0x236F5A)

        private static func color(_ light: Int, dark: Int) -> UIColor {
            UIColor { traits in
                let rgb = traits.userInterfaceStyle == .dark ? dark : light
                return UIColor(
                    red: CGFloat(rgb >> 16) / 255, green: CGFloat((rgb >> 8) & 255) / 255,
                    blue: CGFloat(rgb & 255) / 255, alpha: 1)
            }
        }
    }
#endif

extension Color {
    #if os(iOS)
        static let koroAccent = Color(.sRGB, red: 0, green: 157 / 255, blue: 123 / 255)
    #else
        static let koroAccent = Color.accentColor
    #endif
}

extension View {
    // Apply to the content inside navigation, so the toolbar keeps its native tint.
    func koroControls() -> some View {
        #if os(iOS)
            tint(Color.koroAccent)
        #else
            self
        #endif
    }

    func koroActionText() -> some View {
        #if os(iOS)
            tint(Color(uiColor: KoroTheme.link))
        #else
            self
        #endif
    }

    func koroPage(_ enabled: Bool = true) -> some View {
        #if os(iOS)
            scrollContentBackground(enabled ? .hidden : .automatic).background(enabled ? Color(uiColor: KoroTheme.page) : .clear)
        #else
            self
        #endif
    }

    func koroRow(_ enabled: Bool = true) -> some View {
        #if os(iOS)
            listRowBackground(enabled ? Color(uiColor: KoroTheme.card) : nil)
        #else
            self
        #endif
    }
}
