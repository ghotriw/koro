import Foundation

public enum DocumentError: Error, Equatable, Sendable {
    /// The document declares a schema this code does not read. It is never reinterpreted.
    case unsupportedVersion(Int)
}

extension DocumentError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .unsupportedVersion(let version):
            "The chapter document uses schema version \(version); this build reads version \(ChapterDocument.schemaVersion)."
        }
    }
}

/// The canonical JSON of a chapter document: compact, keys sorted, slashes and non-ASCII text unescaped.
/// Equal documents encode to equal bytes, which a later `documentHash` relies on.
public enum DocumentCodec {
    public static func encode(_ document: ChapterDocument) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(document)
    }

    /// Checks the schema version first, so a document of another version reports that, not a field error.
    public static func decode(_ data: Data) throws -> ChapterDocument {
        struct Header: Decodable { let version: Int }
        let decoder = JSONDecoder()
        let header = try decoder.decode(Header.self, from: data)
        guard header.version == ChapterDocument.schemaVersion else {
            throw DocumentError.unsupportedVersion(header.version)
        }
        return try decoder.decode(ChapterDocument.self, from: data)
    }
}
