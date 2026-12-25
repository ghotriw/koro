#if os(iOS)
    import UIKit
    public typealias PlatformImage = UIImage
#else
    import AppKit
    public typealias PlatformImage = NSImage
#endif

public struct CoverImageManager {
    public static let shared = CoverImageManager()

    /// Decoded covers by file name, up to 64 MB. A name is never given to another cover.
    private static let decoded: NSCache<NSString, PlatformImage> = {
        let cache = NSCache<NSString, PlatformImage>()
        cache.totalCostLimit = 64 << 20
        return cache
    }()

    private var coversDirectoryURL: URL {
        let url = LibraryFiles.current.covers
        if !FileManager.default.fileExists(atPath: url.path) {
            try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        }
        return url
    }

    public func saveImage(_ image: PlatformImage) -> String? {
        #if os(macOS)
            guard image.size.width > 0, image.size.height > 0,
                let bitmap = NSBitmapImageRep(
                    bitmapDataPlanes: nil, pixelsWide: 600, pixelsHigh: 600,
                    bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                    colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
                let context = NSGraphicsContext(bitmapImageRep: bitmap)
            else { return nil }
            let scale = 600 / min(image.size.width, image.size.height)
            let width = image.size.width * scale
            let height = image.size.height * scale
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = context
            image.draw(in: CGRect(x: (600 - width) / 2, y: (600 - height) / 2, width: width, height: height))
            NSGraphicsContext.restoreGraphicsState()
            guard let data = bitmap.representation(using: .jpeg, properties: [.compressionFactor: 0.7]) else {
                return nil
            }
        #else
            // 1. Square crop and resize to 600x600
            guard let squareImage = prepareImage(image, size: CGSize(width: 600, height: 600)) else { return nil }

            // 2. Convert to JPEG data
            guard let data = squareImage.jpegData(compressionQuality: 0.7) else { return nil }

        #endif
        // 3. Save to disk with unique name
        let fileName = "\(UUID().uuidString).jpg"
        let fileURL = coversDirectoryURL.appendingPathComponent(fileName)

        do {
            try data.write(to: fileURL)
            return fileName
        } catch {
            print("Failed to save cover image: \(error)")
            return nil
        }
    }

    public func deleteImage(named name: String?) {
        guard let name = name else { return }
        let fileURL = coversDirectoryURL.appendingPathComponent(name)
        try? FileManager.default.removeItem(at: fileURL)
        Self.decoded.removeObject(forKey: name as NSString)
    }

    public func getURL(for name: String?) -> URL? {
        guard let name = name else { return nil }
        let fileURL = coversDirectoryURL.appendingPathComponent(name)
        return FileManager.default.fileExists(atPath: fileURL.path) ? fileURL : nil
    }

    /// The cover, read once and then kept while memory allows. Nil without a file or when it is not an image.
    public func image(named name: String?) -> PlatformImage? {
        guard let name else { return nil }
        if let image = Self.decoded.object(forKey: name as NSString) { return image }
        guard let url = getURL(for: name), let image = PlatformImage(contentsOfFile: url.path) else { return nil }
        Self.decoded.setObject(image, forKey: name as NSString, cost: Int(image.size.width * image.size.height) * 4)
        return image
    }

    #if os(iOS)
        private func prepareImage(_ image: PlatformImage, size: CGSize) -> PlatformImage? {
            // In pixels: by default the image gets the scale of the screen.
            let format = UIGraphicsImageRendererFormat.default()
            format.scale = 1
            let renderer = UIGraphicsImageRenderer(size: size, format: format)
            return renderer.image { context in
                let aspectWidth = size.width / image.size.width
                let aspectHeight = size.height / image.size.height
                let aspectRatio = max(aspectWidth, aspectHeight)

                let drawWidth = image.size.width * aspectRatio
                let drawHeight = image.size.height * aspectRatio
                let drawX = (size.width - drawWidth) / 2
                let drawY = (size.height - drawHeight) / 2

                image.draw(in: CGRect(x: drawX, y: drawY, width: drawWidth, height: drawHeight))
            }
        }
    #endif
}
