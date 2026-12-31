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
    var size = 22.0
    var lineSpacing = 1.55

    var characterSpacing = 0.0
    var wordSpacing = 0.0
    var margins = 0.0
    var light = ReaderColors.light
    var dark = ReaderColors.dark

    var typography: ReaderStyle {
        get {
            var copy = self
            copy.light = .light
            copy.dark = .dark
            return copy
        }
        set {
            let palettes = (light, dark)
            self = newValue
            (light, dark) = palettes
        }
    }

    func lineHeight(for font: PlatformFont, isHeading: Bool = false) -> CGFloat {
        guard isHeading else { return font.pointSize * lineSpacing }
        let scale = font.pointSize / size
        return font.pointSize * max(1.1, 1 + (lineSpacing - 1) / (scale * scale))
    }

    func margin(width: CGFloat) -> CGFloat {
        // Use the full negative half of the slider to remove the existing inset.
        margins < 0 ? 20 * (1 + margins / 10) : 20 + width * margins / 100
    }

    // Both adjustments are percentages of the type size. Spaces get both.
    func applySpacing(to text: NSMutableAttributedString) {
        let whole = NSRange(location: 0, length: text.length)
        if characterSpacing != 0 {
            text.addAttribute(.kern, value: size * characterSpacing / 100, range: whole)
        }
        guard wordSpacing != 0 else { return }
        let string = text.string as NSString
        let spaces = CharacterSet(charactersIn: " \u{a0}")
        let kern = size * (characterSpacing + wordSpacing) / 100
        var remaining = whole
        while remaining.length > 0 {
            let space = string.rangeOfCharacter(from: spaces, range: remaining)
            guard space.location != NSNotFound else { break }
            text.addAttribute(.kern, value: kern, range: space)
            remaining = NSRange(location: NSMaxRange(space), length: whole.length - NSMaxRange(space))
        }
    }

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

    mutating func cancel() {
        self = ReaderStyleDraft(initial)
    }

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
    let cancel: () -> Void

    @Environment(\.colorScheme) private var scheme

    private var colors: Binding<ReaderColors> { scheme == .dark ? $style.dark : $style.light }
    private var defaults: ReaderColors { scheme == .dark ? .dark : .light }

    private var preview: Text {
        let text = NSMutableAttributedString(string: sample)
        style.applySpacing(to: text)
        var preview = AttributedString(sample)
        text.enumerateAttribute(.kern, in: NSRange(location: 0, length: text.length)) { value, range, _ in
            if let kern = value as? Double, let range = Range(range, in: preview) {
                preview[range].kern = kern
            }
        }
        return Text(preview)
    }

    var body: some View {
        NavigationStack {
            GeometryReader { bounds in
                VStack(spacing: 0) {
                    let family = prepared == style.family ? style.family : ReaderFamily.standard
                    let font = family.font(size: style.size, weight: style.weight)
                    let paint = ReaderPaint(style)
                    preview
                        .foregroundStyle(Color(paint.ink))
                        .font(Font(font as CTFont))
                        .lineHeight(.exact(points: style.lineHeight(for: font)))
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, style.margin(width: bounds.size.width))
                        .frame(height: min(210, bounds.size.height * 0.34), alignment: .top)
                        .clipped()
                        .mask(LinearGradient(colors: [.black, .black, .black, .clear],
                                             startPoint: .top, endPoint: .bottom))
                        .padding(.top, 12)
                        .background(Color(paint.page))
                        .accessibilityIdentifier("styleSample")
                    Divider()
                    settings
                }
            }
            .navigationTitle("Reading Style")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", systemImage: "xmark", role: .cancel) {
                        cancel()
                        dismiss()
                    }
                    .labelStyle(.iconOnly)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done", systemImage: "checkmark", role: .confirm) { dismiss() }
                        .labelStyle(.iconOnly).koroControls()
                }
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

    private func pickerLabel(_ title: LocalizedStringKey, systemImage: String) -> some View {
        HStack(spacing: 14) {
            Image(systemName: systemImage)
                .foregroundStyle(.primary)
                .frame(width: 34)
                .accessibilityHidden(true)
            Text(title)
        }
    }

    private var settings: some View {
        Form {
            Picker(selection: Binding(get: { style.family }, set: { family in
                style.family = family
                if !family.weights.contains(style.weight) { style.weight = .regular }
            })) {
                ForEach(ReaderFamily.allCases, id: \.self) { family in
                    Text(family.rawValue).font(Font(family.font(size: 17, weight: .regular) as CTFont)).tag(family)
                }
            } label: {
                pickerLabel("Font", systemImage: "textformat")
            }
            .alignmentGuide(.listRowSeparatorLeading) { _ in 0 }
            if unavailable == style.family {
                Text("This font is unavailable. Using San Francisco.").foregroundStyle(.secondary)
            }
            if style.family.weights.count > 1 {
                Picker(selection: $style.weight) {
                    ForEach(style.family.weights, id: \.self) { Text($0.rawValue).tag($0) }
                } label: {
                    pickerLabel("Weight", systemImage: "bold")
                }
                .alignmentGuide(.listRowSeparatorLeading) { _ in 0 }
            }
            adjustment("Font size", $style.size, in: 12...40, display: Int(style.size).formatted(),
                       identifier: "readerFontSize") {
                Image(systemName: "textformat.size")
            }
            adjustment("Line spacing", $style.lineSpacing, in: 0.8...2.5, step: 0.05,
                       display: style.lineSpacing.formatted(.number.precision(.fractionLength(2)))) {
                Image(systemName: "arrow.up.and.down.text.horizontal")
                    .font(.subheadline)
            }
            percentage("Character spacing", $style.characterSpacing, in: -10...10) {
                Image(systemName: "textformat.characters.arrow.left.and.right")
                    .font(.footnote)
            }
            percentage("Word spacing", $style.wordSpacing, in: -20...20) {
                Image(systemName: "text.word.spacing")
            }
            percentage("Margins", $style.margins, in: -10...10) {
                Image(systemName: "inset.filled.rectangle.portrait")
                    .font(.subheadline)
            }
            ResetSection(title: "Reset Typography", question: "Reset typography?", isDefault: style.typography == ReaderStyle()) {
                style.typography = ReaderStyle()
            }
            Section("Colors") {
                percentage("Text contrast", colors.contrast, in: 0...100) {
                    Image(systemName: "circle.lefthalf.filled")
                }
                percentage("Background brightness", colors.brightness, in: 0...100) {
                    Image(systemName: "sun.max")
                }
                percentage("Warmth", colors.warmth, in: -100...100) {
                    Image(systemName: "thermometer.medium")
                }
            }
            ResetSection(title: "Reset Colors", question: "Reset colors?", isDefault: colors.wrappedValue == defaults) {
                colors.wrappedValue = defaults
            }
        }
        .koroControls()
        .formStyle(.grouped)
    }

    private struct ResetSection: View {
        let title: LocalizedStringKey
        let question: LocalizedStringKey
        let isDefault: Bool
        let reset: () -> Void
        @State private var confirmsReset = false

        var body: some View {
            Section {
                Button(role: .destructive) {
                    confirmsReset = true
                } label: {
                    Text(title).frame(maxWidth: .infinity)
                }
                .disabled(isDefault)
                .alert(question, isPresented: $confirmsReset) {
                    Button("Cancel", role: .cancel) {}
                    Button("Reset", role: .destructive, action: reset)
                }
            }
        }
    }

    private func percentage(_ title: String, _ value: Binding<Double>, in range: ClosedRange<Double>,
                            @ViewBuilder icon: () -> some View) -> some View {
        adjustment(title, value, in: range,
                   display: (value.wrappedValue / 100).formatted(.percent.precision(.fractionLength(0))), icon: icon)
    }

    private func adjustment(_ title: String, _ value: Binding<Double>, in range: ClosedRange<Double>,
                            step: Double = 1, display: String, identifier: String? = nil,
                            @ViewBuilder icon: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            HStack(spacing: 14) {
                icon()
                    .frame(width: 34)
                    .accessibilityHidden(true)
                let slider = Slider(value: value, in: range, step: step) { Text(title) }
                    .labelsHidden()
                    .accessibilityValue(display)
                let reading = Text(display)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .frame(minWidth: 54, alignment: .trailing)
                    .fixedSize()
                if let identifier {
                    slider.accessibilityIdentifier(identifier + "Slider")
                    reading.accessibilityIdentifier(identifier)
                } else {
                    slider
                    reading
                }
            }
        }
        .padding(.vertical, 6)
        .listRowInsets(.trailing, 12)
    }
}

/// The style is one value in the settings.
nonisolated extension ReaderStyle: RawRepresentable {
    init?(rawValue: String) {
        let parts = rawValue.split(separator: "|").map(String.init)
        guard [3, 4, 7, 13].contains(parts.count), let family = ReaderFamily(rawValue: parts[0]), let size = Double(parts[1]),
            let spacing = Double(parts[2])
        else { return nil }
        let weight = parts.count >= 4 ? ReaderFontWeight(rawValue: parts[3]) : .regular
        guard let weight, family.weights.contains(weight) else { return nil }
        self.init(family: family, weight: weight, size: size, lineSpacing: spacing)
        if parts.count >= 7 {
            guard let characters = Double(parts[4]), (-10...10).contains(characters),
                let words = Double(parts[5]), (-20...20).contains(words),
                let margin = Double(parts[6]), (-10...10).contains(margin)
            else { return nil }
            characterSpacing = characters
            wordSpacing = words
            margins = margin
        }
        if parts.count == 13 {
            guard let light = ReaderColors(values: parts[7...9].compactMap(Double.init)),
                let dark = ReaderColors(values: parts[10...12].compactMap(Double.init)) else { return nil }
            self.light = light
            self.dark = dark
        }
    }

    var rawValue: String {
        let colors = (light.values + dark.values).map { String($0) }.joined(separator: "|")
        return "\(family.rawValue)|\(size)|\(lineSpacing)|\(weight.rawValue)|\(characterSpacing)|\(wordSpacing)|\(margins)|\(colors)"
    }
}
