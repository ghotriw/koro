import CoreText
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
    var weight = ReaderFontWeight.regular
    var size = 19.0
    var lineSpacing = 1.25
}

nonisolated enum ReaderFontWeight: String, CaseIterable, Sendable {
    case light = "Light"
    case regular = "Regular"
    case medium = "Medium"

    func systemWeight(bold: Bool) -> PlatformFont.Weight {
        if bold { return self == .light ? .semibold : .bold }
        switch self {
        case .light: return .light
        case .regular: return .regular
        case .medium: return .medium
        }
    }
}

nonisolated enum ReaderFamily: String, CaseIterable, Sendable {
    case standard = "San Francisco"
    case serif = "New York"
    case monospaced = "Monospaced"
    case rounded = "Rounded"
    case athelas = "Athelas"
    case avenir = "Avenir Next"
    case canela = "Canela"
    case charter = "Charter"
    case georgia = "Georgia"
    case iowan = "Iowan Old Style"
    case palatino = "Palatino"
    case proxima = "Proxima Nova"
    case publico = "Publico"
    case seravek = "Seravek"
    case times = "Times New Roman"

    var weights: [ReaderFontWeight] {
        switch self {
        case .standard, .monospaced, .rounded, .avenir, .proxima:
            ReaderFontWeight.allCases
        case .serif, .canela, .seravek: [.regular, .medium]
        default: [.regular]
        }
    }

    private func face(_ weight: ReaderFontWeight, bold: Bool, italic: Bool) -> String? {
        let normal = bold ? "Bold" : "Regular"
        let suffix = italic ? "Italic" : ""
        let styled = bold ? "Bold" + suffix : italic ? "Italic" : "Roman"
        switch self {
        case .standard, .serif, .monospaced, .rounded: return nil
        case .athelas: return "Athelas-" + (italic ? styled : normal)
        case .avenir:
            let name =
                bold ? (weight == .light ? "DemiBold" : "Bold") : (weight == .light ? "UltraLight" : weight.rawValue)
            return "AvenirNext-" + (italic && name == "Regular" ? "Italic" : name + suffix)
        case .canela: return "CanelaText-" + (bold ? "Bold" : weight.rawValue) + suffix
        case .charter: return "Charter-" + styled
        case .georgia: return "Georgia" + (bold || italic ? "-" + styled : "")
        case .iowan: return "IowanOldStyle-" + styled
        case .palatino: return "Palatino-" + styled
        case .proxima:
            let name = bold ? (weight == .light ? "Semibold" : "Bold") : weight.rawValue
            return "ProximaNova-" + name + (italic ? "It" : "")
        case .publico: return "PublicoText-" + styled
        case .seravek:
            let name = bold ? "Bold" : weight == .regular ? "" : weight.rawValue
            return name.isEmpty && !italic ? "Seravek" : "Seravek-" + name + suffix
        case .times: return "TimesNewRomanPS" + (bold || italic ? "-" + styled : "") + "MT"
        }
    }

    func font(size: CGFloat, weight: ReaderFontWeight, bold: Bool = false, italic: Bool = false) -> PlatformFont {
        let weight = weights.contains(weight) ? weight : .regular
        if let name = face(weight, bold: bold, italic: italic), let font = PlatformFont(name: name, size: size) {
            return font
        }
        let base = PlatformFont.systemFont(ofSize: size, weight: weight.systemWeight(bold: bold))
        if self == .standard && !italic { return base }
        var descriptor = base.fontDescriptor
        #if os(macOS)
            if italic { descriptor = descriptor.withSymbolicTraits(descriptor.symbolicTraits.union(.italic)) }
        #else
            if italic {
                descriptor = descriptor.withSymbolicTraits(descriptor.symbolicTraits.union(.traitItalic)) ?? descriptor
            }
        #endif
        switch self {
        case .serif: descriptor = descriptor.withDesign(.serif) ?? descriptor
        case .rounded: descriptor = descriptor.withDesign(.rounded) ?? descriptor
        case .monospaced: descriptor = descriptor.withDesign(.monospaced) ?? descriptor
        default: break
        }
        #if os(macOS)
            return PlatformFont(descriptor: descriptor, size: size) ?? base
        #else
            return PlatformFont(descriptor: descriptor, size: size)
        #endif
    }

    func prepare(isAvailable: (String) -> Bool = { PlatformFont(name: $0, size: 20) != nil }) async -> Bool {
        // Weight changes and Markdown styling can use any of these faces without another prepare call.
        var names = Set<String>()
        for weight in weights {
            for bold in [false, true] {
                for italic in [false, true] {
                    if let name = face(weight, bold: bold, italic: italic) { names.insert(name) }
                }
            }
        }
        let missing = names.filter { !isAvailable($0) }
        guard !missing.isEmpty else { return true }
        let descriptors = missing.map {
            CTFontDescriptorCreateWithAttributes([kCTFontNameAttribute: $0] as CFDictionary)
        }
        await withCheckedContinuation { continuation in
            let started = CTFontDescriptorMatchFontDescriptorsWithProgressHandler(descriptors as CFArray, nil) {
                @Sendable state, _ in
                if state == .didFinish { continuation.resume() }
                return true
            }
            if !started { continuation.resume() }
        }
        return missing.allSatisfy(isAvailable)
    }
}

struct ReaderStylePicker: View {
    @Binding var style: ReaderStyle
    let unavailable: ReaderFamily?

    var body: some View {
        Form {
            Picker("Font", selection: Binding(get: { style.family }, set: { family in
                style.family = family
                if !family.weights.contains(style.weight) { style.weight = .regular }
            })) {
                ForEach(ReaderFamily.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }
            if unavailable == style.family {
                Text("This font is unavailable. Using San Francisco.").foregroundStyle(.secondary)
            }
            if style.family.weights.count > 1 {
                Picker("Weight", selection: $style.weight) {
                    ForEach(style.family.weights, id: \.self) { Text($0.rawValue).tag($0) }
                }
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
        guard (3...4).contains(parts.count), let family = ReaderFamily(rawValue: parts[0]), let size = Double(parts[1]),
            let spacing = Double(parts[2])
        else { return nil }
        let weight = parts.count == 4 ? ReaderFontWeight(rawValue: parts[3]) : .regular
        guard let weight, family.weights.contains(weight) else { return nil }
        self.init(family: family, weight: weight, size: size, lineSpacing: spacing)
    }

    var rawValue: String { "\(family.rawValue)|\(size)|\(lineSpacing)|\(weight.rawValue)" }
}
