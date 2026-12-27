import SwiftUI

#if os(macOS)
    typealias PlatformFont = NSFont
    typealias PlatformColor = NSColor
    typealias PlatformImage = NSImage
#else
    typealias PlatformFont = UIFont
    typealias PlatformColor = UIColor
    typealias PlatformImage = UIImage
#endif

/// How the user likes to read.
nonisolated struct ReaderStyle: Hashable, Sendable {
    var family = ReaderFamily.serif
    var size = 19.0
    var lineSpacing = 1.25
}

nonisolated enum ReaderFamily: String, CaseIterable, Sendable {
    case standard = "San Francisco"
    case serif = "New York"
    case rounded = "Rounded"
    case monospaced = "Monospaced"
    case athelas = "Athelas"
    case avenir = "Avenir Next"
    case charter = "Charter"
    case georgia = "Georgia"
    case iowan = "Iowan Old Style"
    case palatino = "Palatino"
    case times = "Times New Roman"

    /// The font of the family, or the nearest there is: a trait or a family the system lacks is left out.
    func font(size: CGFloat, bold: Bool = false, italic: Bool = false) -> PlatformFont {
        let base = PlatformFont.systemFont(ofSize: size)
        var descriptor = base.fontDescriptor
        switch self {
        case .standard: break
        case .serif: descriptor = descriptor.withDesign(.serif) ?? descriptor
        case .rounded: descriptor = descriptor.withDesign(.rounded) ?? descriptor
        case .monospaced: descriptor = descriptor.withDesign(.monospaced) ?? descriptor
        default: descriptor = descriptor.withFamily(rawValue)
        }
        #if os(macOS)
            var traits = descriptor.symbolicTraits
            if bold { traits.insert(.bold) }
            if italic { traits.insert(.italic) }
            return NSFont(descriptor: descriptor.withSymbolicTraits(traits), size: size) ?? base
        #else
            var traits = descriptor.symbolicTraits
            if bold { traits.insert(.traitBold) }
            if italic { traits.insert(.traitItalic) }
            return UIFont(descriptor: descriptor.withSymbolicTraits(traits) ?? descriptor, size: size)
        #endif
    }
}

struct ReaderStylePicker: View {
    @Binding var style: ReaderStyle

    var body: some View {
        Form {
            Picker("Font", selection: $style.family) {
                ForEach(ReaderFamily.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }
            Stepper("Size: \(Int(style.size))", value: $style.size, in: 12...40)
            Stepper(
                "Line spacing: \(style.lineSpacing, format: .number.precision(.fractionLength(2)))",
                value: $style.lineSpacing, in: 1...2, step: 0.05)
        }
        .formStyle(.grouped)
        .frame(minWidth: 300, minHeight: 220)
    }
}

/// The style is one value in the settings.
nonisolated extension ReaderStyle: RawRepresentable {
    init?(rawValue: String) {
        let parts = rawValue.split(separator: "|").map(String.init)
        guard parts.count == 3, let family = ReaderFamily(rawValue: parts[0]), let size = Double(parts[1]),
            let spacing = Double(parts[2])
        else { return nil }
        self.init(family: family, size: size, lineSpacing: spacing)
    }

    var rawValue: String { "\(family.rawValue)|\(size)|\(lineSpacing)" }
}
