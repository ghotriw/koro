import SwiftUI

nonisolated struct ReaderColors: Hashable, Sendable {
    var contrast: Double
    var brightness: Double
    var warmth: Double

    static let light = ReaderColors(contrast: 60, brightness: 68, warmth: 10)
    static let dark = ReaderColors(contrast: 85, brightness: 67, warmth: 0)

    var values: [Double] { [contrast, brightness, warmth] }

    init?(values: [Double]) {
        guard values.count == 3, (0...100).contains(values[0]), (0...100).contains(values[1]),
            (-100...100).contains(values[2]) else { return nil }
        self.init(contrast: values[0], brightness: values[1], warmth: values[2])
    }

    init(contrast: Double, brightness: Double, warmth: Double) {
        self.contrast = contrast
        self.brightness = brightness
        self.warmth = warmth
    }

    func palette(dark: Bool) -> ReaderPalette {
        let level = dark ? brightness * 0.64 : 214 + brightness * 0.41
        let tint = warmth < 0 ? SIMD3<Double>(6, 0, -8) : SIMD3<Double>(8, -2, -28)
        let scale = dark ? level / 100 : 1
        let page = (SIMD3(repeating: level) + tint * (warmth / 100 * scale))
            .clamped(lowerBound: .zero, upperBound: SIMD3(repeating: 255))
        let target = SIMD3<Double>(repeating: dark ? 255 : 0)
        let opacity = 0.58 + contrast * 0.0042
        let ink = page + (target - page) * opacity
        let green = dark ? SIMD3<Double>(66, 205, 168) : SIMD3<Double>(0, 117, 92)
        // Keep the highlight closer to the page when the text is faint.
        let highlight = page + (green - page) * (0.1 + contrast * 0.003)
        return ReaderPalette(page: page, ink: ink, link: green * 0.75 + target * 0.25, spoken: highlight)
    }
}

nonisolated struct ReaderPalette {
    let page, ink, link, spoken: SIMD3<Double>
}

nonisolated struct ReaderPaint {
    let page, ink, link, spoken: PlatformColor

    init(_ style: ReaderStyle) {
        let light = style.light.palette(dark: false)
        let dark = style.dark.palette(dark: true)
        func color(_ key: KeyPath<ReaderPalette, SIMD3<Double>>) -> PlatformColor {
            let day = light[keyPath: key] / 255
            let night = dark[keyPath: key] / 255
            return KoroTheme.dynamic { isDark in
                let rgb = isDark ? night : day
                return PlatformColor(red: rgb.x, green: rgb.y, blue: rgb.z, alpha: 1)
            }
        }
        page = color(\.page)
        ink = color(\.ink)
        link = color(\.link)
        spoken = color(\.spoken)
    }
}
