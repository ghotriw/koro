import Foundation
import KoroAlignment
import UniformTypeIdentifiers

nonisolated enum BookInput: Identifiable, Sendable {
    case audio, text

    var id: Self { self }

    func accepts(_ url: URL) -> Bool {
        let ext = url.pathExtension.lowercased()
        if self == .text && ["txt", "md", "markdown"].contains(ext) { return true }
        guard
            let type = UTType(filenameExtension: ext)
                ?? (try? url.resourceValues(forKeys: [.contentTypeKey]).contentType)
        else { return false }
        return contentTypes.contains { type.conforms(to: $0) }
    }

    var contentTypes: [UTType] {
        switch self {
        case .audio: [.audio]
        case .text: [.plainText, UTType(filenameExtension: "md") ?? .plainText]
        }
    }

    enum Loaded: Sendable {
        case audio(directory: URL, copy: URL)
        case text(name: String, contents: String)
    }

    private var extensions: [String] {
        switch self {
        case .text: ["txt", "md", "markdown"]
        case .audio: ["m4a", "mp3", "wav", "aac", "flac", "aiff", "aif", "caf", "m4b", "opus", "ogg"]
        }
    }

    enum Pairing: Sendable {
        case disabled, missingFile, eitherFile
    }

    func load(_ urls: [URL], pairing: Pairing) throws -> [Loaded] {
        let scoped = urls.filter { $0.startAccessingSecurityScopedResource() }
        defer { for url in scoped { url.stopAccessingSecurityScopedResource() } }

        // On iOS a provider can grant access only to the explicitly selected files.
        if pairing == .eitherFile && urls.count == 2,
            let text = urls.first(where: BookInput.text.accepts),
            let audio = urls.first(where: BookInput.audio.accepts),
            text.deletingPathExtension() == audio.deletingPathExtension()
        {
            return try [BookInput.text.read(text), BookInput.audio.read(audio)]
        }
        guard urls.count == 1, let url = urls.first else {
            throw BookAlignmentError.invalidInput("Choose one file or a text and audio pair with the same name.")
        }
        let primary: BookInput = pairing == .eitherFile && !accepts(url) ? (self == .audio ? .text : .audio) : self
        guard primary.accepts(url) else {
            throw BookAlignmentError.invalidInput("Choose a supported audio or text file.")
        }
        let selected = try primary.read(url)
        guard pairing != .disabled else { return [selected] }

        let other: BookInput = primary == .audio ? .text : .audio
        for ext in other.extensions {
            let candidate = url.deletingPathExtension().appendingPathExtension(ext)
            if let match = try? other.read(candidate, relatedTo: url) {
                return [selected, match]
            }
        }
        return [selected]
    }

    private func read(_ url: URL, relatedTo primary: URL? = nil) throws -> Loaded {
        #if os(macOS)
            let presenter = primary.map { RelatedFile(primary: $0, secondary: url) }
            if let presenter { NSFileCoordinator.addFilePresenter(presenter) }
            defer { if let presenter { NSFileCoordinator.removeFilePresenter(presenter) } }
            let coordinator = NSFileCoordinator(filePresenter: presenter)
        #else
            let coordinator = NSFileCoordinator()
        #endif
        var error: NSError?
        var result: Result<Loaded, Error>?
        coordinator.coordinate(readingItemAt: url, error: &error) { source in
            result = Result {
                guard try source.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
                    throw CocoaError(.fileReadUnsupportedScheme)
                }
                switch self {
                case .text:
                    return .text(
                        name: url.lastPathComponent, contents: try AlignmentTranscript.decode(Data(contentsOf: source)))
                case .audio:
                    let (directory, copy) = try Self.stageAudio(from: source)
                    return .audio(directory: directory, copy: copy)
                }
            }
        }
        guard let result else { throw error ?? CocoaError(.fileReadUnknown) }
        return try result.get()
    }

    private static func stageAudio(from url: URL) throws -> (URL, URL) {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("KoroBookInput-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let copy = directory.appendingPathComponent(url.lastPathComponent)
        do {
            try FileManager.default.copyItem(at: url, to: copy)
        } catch {
            try? FileManager.default.removeItem(at: directory)
            throw error
        }
        return (directory, copy)
    }

}

#if os(macOS)
    private nonisolated final class RelatedFile: NSObject, NSFilePresenter {
        let primaryPresentedItemURL: URL?
        let presentedItemURL: URL?
        let presentedItemOperationQueue = OperationQueue()

        init(primary: URL, secondary: URL) {
            primaryPresentedItemURL = primary
            presentedItemURL = secondary
        }
    }
#endif
