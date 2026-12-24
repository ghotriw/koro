import BookImport
import Foundation

/// The versions of the formats the app exchanges and stores. Each is independent: raising one changes no other.
/// Sync checks the protocol, document schema and projection; restore checks the backup format, document schema
/// and projection. Any mismatch refuses the whole exchange before anything changes. The importer version is
/// informational and is never checked. See `docs/books-data-model.md#versions`.
public nonisolated enum FormatVersions {
    /// The sync folder: its layout, `library.json` and the devices' manifests.
    public static let syncProtocol = 3
    /// Layout and item keys of a backup.
    public static let backupFormat = 3
    /// Node kinds and fields of a chapter document.
    public static var documentSchema: Int { ChapterDocument.schemaVersion }
    /// Rules that turn content into text and ranges.
    public static var projection: Int { TextProjection.version }

    /// The SwiftData store's layout. Raised by an incompatible change to the models; the store is then recreated
    /// only after the user confirms (see `LibraryStoreLauncher`).
    public static let store = 2

    /// A format whose version differs from ours.
    public struct Mismatch: Error, Equatable, LocalizedError {
        /// The format's name in the message.
        public let format: String
        /// Who declares `theirs`: "the other device", "this backup".
        public var source = "the other device"
        public let ours: Int
        /// Nil when the other side does not declare it.
        public let theirs: Int?

        public var errorDescription: String? {
            let other = theirs.map { "version \($0)" } ?? "an unknown version"
            return "The \(format) differs: \(source) uses \(other), this version of Koro uses version \(ours)."
        }
    }

    /// The first format of another device's manifest that is not ours, or nil when all match. A missing version
    /// never matches.
    public static func syncMismatch(protocol theirProtocol: Int?, documentSchema: Int?, projection: Int?) -> Mismatch? {
        compare([
            ("sync protocol", syncProtocol, theirProtocol),
            ("chapter document schema", Self.documentSchema, documentSchema),
            ("text projection", Self.projection, projection),
        ])
    }

    /// The first format of a backup's header that is not ours, or nil when all match.
    public static func backupMismatch(format: Int?, documentSchema: Int?, projection: Int?) -> Mismatch? {
        compare(
            [
                ("backup format", backupFormat, format),
                ("chapter document schema", Self.documentSchema, documentSchema),
                ("text projection", Self.projection, projection),
            ], source: "this backup")
    }

    private static func compare(
        _ formats: [(String, Int, Int?)], source: String = "the other device"
    ) -> Mismatch? {
        for (format, ours, theirs) in formats where ours != theirs {
            return Mismatch(format: format, source: source, ours: ours, theirs: theirs)
        }
        return nil
    }
}
