import CoreGraphics
import ImageIO
import SwiftUI
import UniformTypeIdentifiers

/// Images from files, never larger than they are shown: a book can have one of 100 MB.
nonisolated enum Images {
    /// The size in pixels, turned as the image says. Reads only the head of the file.
    static func size(of file: URL) -> CGSize? {
        guard let source = CGImageSourceCreateWithURL(file as CFURL, nil),
            let facts = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
            let width = facts[kCGImagePropertyPixelWidth] as? Double, width > 0,
            let height = facts[kCGImagePropertyPixelHeight] as? Double, height > 0
        else { return nil }
        // From 5 on the image lies on its side.
        let isTurned = (facts[kCGImagePropertyOrientation] as? Int ?? 1) >= 5
        return isTurned ? CGSize(width: height, height: width) : CGSize(width: width, height: height)
    }

    /// The image with its longer side of `side` pixels at most.
    static func load(_ file: URL, side: CGFloat) -> CGImage? {
        CGImageSourceCreateWithURL(file as CFURL, nil).flatMap { load($0, side: side) }
    }

    private static func load(_ source: CGImageSource, side: CGFloat) -> CGImage? {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true, kCGImageSourceThumbnailMaxPixelSize: side,
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }

    static func cover(of file: URL) -> Data? {
        CGImageSourceCreateWithURL(file as CFURL, nil).flatMap(cover)
    }

    static func cover(of data: Data) -> Data? {
        CGImageSourceCreateWithData(data as CFData, nil).flatMap(cover)
    }

    /// A cover of the library: a square of 600 pixels from the middle of the image, as a JPEG.
    private static func cover(_ source: CGImageSource) -> Data? {
        let side = 600
        // Enough for a page; a strip is only a little blurred.
        guard let image = load(source, side: 2400),
            let context = CGContext(
                data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        else { return nil }
        context.setFillColor(gray: 1, alpha: 1)
        context.fill([CGRect(x: 0, y: 0, width: side, height: side)])
        context.interpolationQuality = .high
        let scale = Double(side) / Double(min(image.width, image.height))
        let (width, height) = (Double(image.width) * scale, Double(image.height) * scale)
        let middle = (x: (Double(side) - width) / 2, y: (Double(side) - height) / 2)
        context.draw(image, in: CGRect(x: middle.x, y: middle.y, width: width, height: height))
        let data = NSMutableData()
        guard let square = context.makeImage(),
            let destination = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil)
        else { return nil }
        CGImageDestinationAddImage(destination, square, [kCGImageDestinationLossyCompressionQuality: 0.7] as CFDictionary)
        return CGImageDestinationFinalize(destination) ? data as Data : nil
    }
}

/// The square art of a folder or an entry: its cover, or a colour with the initial of its title.
struct Cover: View {
    let title: String
    var path: String?
    let symbol: String
    let size: CGFloat
    @State private var image: CGImage?
    @Environment(\.displayScale) private var scale

    /// Decoded covers. The name of a file is never given to another cover.
    private static let decoded = NSCache<NSString, CGImage>()

    var body: some View {
        ZStack {
            if let image {
                Image(decorative: image, scale: scale).resizable().scaledToFill()
            } else {
                DrawnCover(title: title, symbol: symbol, size: size)
            }
        }
        .frame(width: size, height: size)
        .clipShape(.rect(cornerRadius: size / 10, style: .continuous))
        .accessibilityHidden(true)
        .task(id: path) { await load() }
    }

    private func load() async {
        guard let path else {
            image = nil
            return
        }
        let side = size * scale
        let key = "\(side) \(path)" as NSString
        if let known = Self.decoded.object(forKey: key) {
            image = known
            return
        }
        let loaded = try? await blocking { Images.load(URL(filePath: path), side: side) }
        guard !Task.isCancelled else { return }
        image = loaded ?? nil
        if let image { Self.decoded.setObject(image, forKey: key) }
    }
}

/// The art of what has no cover, without the round corners.
struct DrawnCover: View {
    let title: String
    let symbol: String
    let size: CGFloat

    var body: some View {
        let color = Self.color(for: title)
        ZStack {
            LinearGradient(colors: [color, color.opacity(0.6)], startPoint: .topLeading, endPoint: .bottomTrailing)
            if size >= 100 {
                Text(Self.initial(of: title))
                    .font(.system(size: size * 0.4, weight: .bold, design: .serif))
                    .foregroundStyle(.white.opacity(0.8))
                Image(systemName: symbol)
                    .font(.system(size: size * 0.15))
                    .foregroundStyle(.white.opacity(0.5))
                    .padding(8)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
            } else {
                Image(systemName: symbol).font(.system(size: size * 0.45)).foregroundStyle(.white)
            }
        }
        .frame(width: size, height: size)
    }

    /// Always the same for a title.
    private static func color(for title: String) -> Color {
        let hash = title.utf8.reduce(UInt32(0)) { ($0 &+ UInt32($1)) &* 31 }
        return Color(hue: Double(hash % 360) / 360, saturation: 0.4, brightness: 0.8)
    }

    /// Without the number a title can begin with, such as "05 - ".
    private static func initial(of title: String) -> String {
        let rest = title.drop { $0.isNumber || $0.isWhitespace || $0.isPunctuation }
        return (rest.first ?? title.first).map { String($0).uppercased() } ?? ""
    }
}
