import CoreText
import SwiftUI

#if os(macOS)
    typealias ReaderFont = NSFont
#else
    typealias ReaderFont = UIFont
#endif

enum ReaderFontWeight: String, CaseIterable {
    case light = "Light"
    case regular = "Regular"
    case medium = "Medium"

    func systemWeight(bold: Bool) -> ReaderFont.Weight {
        if bold { return self == .light ? .semibold : .bold }
        switch self {
        case .light: return .light
        case .regular: return .regular
        case .medium: return .medium
        }
    }
}

enum ReaderFontDesign: String, CaseIterable, Identifiable {
    // Preserve the original AppStorage values.
    case standard = "Standard"
    case serif = "Serif"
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

    var id: String { rawValue }
    var title: String {
        switch self {
        case .standard: "San Francisco"
        case .serif: "New York"
        default: rawValue
        }
    }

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

    func font(size: CGFloat, weight: ReaderFontWeight, bold: Bool = false, italic: Bool = false) -> ReaderFont {
        let weight = weights.contains(weight) ? weight : .regular
        if let name = face(weight, bold: bold, italic: italic), let font = ReaderFont(name: name, size: size) {
            return font
        }
        let base = ReaderFont.systemFont(ofSize: size, weight: weight.systemWeight(bold: bold))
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
            return ReaderFont(descriptor: descriptor, size: size) ?? base
        #else
            return ReaderFont(descriptor: descriptor, size: size)
        #endif
    }

    func prepare(isAvailable: (String) -> Bool = { ReaderFont(name: $0, size: 20) != nil }) async -> Bool {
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
