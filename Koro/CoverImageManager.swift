#if os(iOS)
    import UIKit
#else
    import AppKit
#endif

struct CoverImageManager {
    static let shared = CoverImageManager()

    private let coversDirectoryName = "Covers"

    private var coversDirectoryURL: URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let url = docs.appendingPathComponent(coversDirectoryName)
        if !FileManager.default.fileExists(atPath: url.path) {
            try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        }
        return url
    }

    func saveImage(_ image: PlatformImage) -> String? {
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

    func deleteImage(named name: String?) {
        guard let name = name else { return }
        let fileURL = coversDirectoryURL.appendingPathComponent(name)
        try? FileManager.default.removeItem(at: fileURL)
    }

    func getURL(for name: String?) -> URL? {
        guard let name = name else { return nil }
        let fileURL = coversDirectoryURL.appendingPathComponent(name)
        return FileManager.default.fileExists(atPath: fileURL.path) ? fileURL : nil
    }

    #if os(iOS)
        private func prepareImage(_ image: PlatformImage, size: CGSize) -> PlatformImage? {
            let renderer = UIGraphicsImageRenderer(size: size)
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
