import Foundation
import OSLog

/// A model published on Hugging Face, pinned to one commit. Read from `<id>.modelpack.json`,
/// which `./models.sh publish` writes.
public struct ModelPack: Sendable, Equatable, Decodable {
    public struct File: Sendable, Equatable, Decodable {
        public let path: String
        public let size: Int64
        public let sha256: String
    }

    public let id: String
    public let repository: String
    public let revision: String
    public let files: [File]

    public var totalBytes: Int64 { files.reduce(0) { $0 + $1.size } }

    /// Names the installer uses for its own files next to the model's.
    static let marker = ".installed"
    static let serviceSuffixes = [".verified", ".resume", ".download"]

    public static func load(from url: URL) throws -> ModelPack {
        try decode(Data(contentsOf: url))
    }

    public static func decode(_ data: Data) throws -> ModelPack {
        let pack: ModelPack
        do {
            pack = try JSONDecoder().decode(ModelPack.self, from: data)
        } catch {
            throw ModelStoreError.invalidManifest(String(describing: error))
        }
        try pack.validate()
        return pack
    }

    public static func discover(in bundle: Bundle) -> [ModelPack] {
        let manifests = (bundle.urls(forResourcesWithExtension: "json", subdirectory: nil) ?? [])
            .filter { $0.lastPathComponent.hasSuffix(".modelpack.json") }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        return manifests.compactMap { url in
            do {
                return try load(from: url)
            } catch {
                Logger(subsystem: "com.koro.models", category: "manifest")
                    .error(
                        "Skipping \(url.lastPathComponent, privacy: .public): \(String(describing: error), privacy: .public)"
                    )
                return nil
            }
        }
    }

    public func url(for file: File) -> URL {
        var allowed = CharacterSet.urlPathAllowed
        allowed.remove(charactersIn: "#?")
        let path = file.path.split(separator: "/")
            .map { $0.addingPercentEncoding(withAllowedCharacters: allowed)! }
            .joined(separator: "/")
        return URL(string: "https://huggingface.co/\(repository)/resolve/\(revision)/\(path)")!
    }

    private func validate() throws {
        func require(_ condition: Bool, _ message: @autoclosure () -> String) throws {
            guard condition else { throw ModelStoreError.invalidManifest(message()) }
        }
        func isSafe(_ path: String) -> Bool {
            !path.isEmpty
                && path.split(separator: "/", omittingEmptySubsequences: false)
                    .allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." }
        }
        // The id and revision name folders that are later deleted, so neither may escape its parent.
        try require(isSafe(id) && !id.contains("/") && !id.hasPrefix("."), "Bad id \(id)")
        try require(
            repository.split(separator: "/").count == 2 && isSafe(repository)
                && URL(string: "https://huggingface.co/\(repository)") != nil, "Bad repository \(repository)")
        try require(revision.count == 40 && revision.allSatisfy(\.isHexDigit), "Bad revision \(revision)")
        try require(!files.isEmpty, "No files")
        var seen = Set<String>()
        for file in files {
            try require(isSafe(file.path), "Unsafe path \(file.path)")
            try require(
                file.path != Self.marker && !Self.serviceSuffixes.contains(where: file.path.hasSuffix),
                "Reserved path \(file.path)")
            try require(seen.insert(file.path).inserted, "Duplicate path \(file.path)")
            try require(file.size > 0, "Bad size for \(file.path)")
            try require(
                file.sha256.count == 64 && file.sha256.allSatisfy { "0123456789abcdef".contains($0) },
                "Bad sha256 for \(file.path)")
        }
    }
}
