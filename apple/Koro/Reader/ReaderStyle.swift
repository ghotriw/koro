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

    static func sample(_ text: String, at offset: Int) -> String {
        let units = text.utf16
        var start = units.index(units.startIndex, offsetBy: offset, limitedBy: units.endIndex) ?? units.endIndex
        if start < units.endIndex, UTF16.isTrailSurrogate(units[start]) {
            start = units.index(before: start)
        }
        var excerpt = units[start...].prefix(1024)
        if let last = excerpt.last, UTF16.isLeadSurrogate(last) { excerpt = excerpt.dropLast() }
        let sample = String(decoding: excerpt, as: UTF16.self).trimmingCharacters(in: .whitespacesAndNewlines)
        if !sample.isEmpty { return sample }
        var tail = units.suffix(1024)
        if let first = tail.first, UTF16.isTrailSurrogate(first) { tail = tail.dropFirst() }
        let fallback = String(decoding: tail, as: UTF16.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return fallback.isEmpty ? "Aa" : fallback
    }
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

struct ReaderStyleDraft {
    private let initial: ReaderStyle
    var value: ReaderStyle
    var prepared: ReaderFamily?

    init(_ style: ReaderStyle) {
        initial = style
        value = style
    }

    var preference: ReaderStyle? { value == initial ? nil : value }

    func preparedStyle(for current: ReaderStyle) -> ReaderStyle? {
        let requested = preference ?? current
        return prepared == requested.family ? requested : nil
    }
}

struct ReaderStylePicker: View {
    @Binding var style: ReaderStyle
    let sample: String
    @Environment(\.dismiss) private var dismiss
    @State private var unavailable: ReaderFamily?
    @Binding var prepared: ReaderFamily?

    private func previewLineHeight(for font: PlatformFont) -> CGFloat {
        // SwiftUI's .multiple uses the point size. TextKit scales the natural line height.
        #if os(macOS)
            let natural = NSLayoutManager().defaultLineHeight(for: font)
        #else
            let natural = font.lineHeight
        #endif
        return natural * style.lineSpacing
    }

    var body: some View {
        NavigationStack {
            GeometryReader { bounds in
                VStack(spacing: 0) {
                    let family = prepared == style.family ? style.family : ReaderFamily.standard
                    let font = family.font(size: style.size, weight: style.weight)
                    Text(verbatim: sample)
                        .font(Font(font as CTFont))
                        .lineHeight(.exact(points: previewLineHeight(for: font)))
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 24)
                        .frame(height: min(210, bounds.size.height * 0.34), alignment: .top)
                        .clipped()
                        .mask(LinearGradient(colors: [.black, .black, .black, .clear],
                                             startPoint: .top, endPoint: .bottom))
                        .padding(.top, 12)
                        .accessibilityIdentifier("styleSample")
                    Divider()
                    settings
                }
            }
            .navigationTitle("Text Style")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
        .task(id: style.family) {
            let family = style.family
            unavailable = nil
            let available = await family.prepare()
            guard !Task.isCancelled else { return }
            prepared = available ? family : nil
            unavailable = available ? nil : family
        }
    }

    private var settings: some View {
        Form {
            Picker("Font", selection: Binding(get: { style.family }, set: { family in
                style.family = family
                if !family.weights.contains(style.weight) { style.weight = .regular }
            })) {
                ForEach(ReaderFamily.allCases, id: \.self) { family in
                    Text(family.rawValue).font(Font(family.font(size: 17, weight: .regular) as CTFont)).tag(family)
                }
            }
            if unavailable == style.family {
                Text("This font is unavailable. Using San Francisco.").foregroundStyle(.secondary)
            }
            if style.family.weights.count > 1 {
                Picker("Weight", selection: $style.weight) {
                    ForEach(style.family.weights, id: \.self) { Text($0.rawValue).tag($0) }
                }
            }
            VStack(alignment: .leading) {
                Text("Font size: \(Int(style.size))")
                    .accessibilityIdentifier("readerFontSize")
                Slider(value: $style.size, in: 12...40, step: 1) { Text("Font size") }
                    .labelsHidden()
                    .accessibilityIdentifier("readerFontSizeSlider")
            }
            VStack(alignment: .leading) {
                Text("Line spacing: \(style.lineSpacing, format: .number.precision(.fractionLength(2)))")
                Slider(value: $style.lineSpacing, in: 1...2, step: 0.05) { Text("Line spacing") }
                    .labelsHidden()
            }
        }
        .formStyle(.grouped)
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
