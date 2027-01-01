import Foundation

/// A folder the app may use until this is released. Opening one can take long, as with a server that does not answer: not for the main thread.
nonisolated final class OpenFolder: Sendable {
    let url: URL
    private let isScoped: Bool

    /// None when the system does not let the app into it.
    init?(_ url: URL) {
        // False also for a folder that needs no permission, so whether it can be listed decides. What was begun ends with this object, also when
        // there is none in the end.
        isScoped = url.startAccessingSecurityScopedResource()
        self.url = url
        // A bookmark follows a deleted folder into the Trash, where everything still works until that is emptied.
        guard !url.resolvingSymlinksInPath().pathComponents.contains(where: { $0 == ".Trash" || $0 == ".Trashes" }),
            (try? FileManager.default.contentsOfDirectory(atPath: url.path(percentEncoded: false))) != nil
        else { return nil }
    }

    deinit { if isScoped { url.stopAccessingSecurityScopedResource() } }

    /// LiveContainer can hand out a copy of the picked folder, where everything works and nothing is shared.
    var isCopy: Bool {
        let path = url.resolvingSymlinksInPath().path(percentEncoded: false)
        #if os(macOS)
            return path.contains("/Library/Containers/")
        #else
            return path.contains("/Containers/Data/")
        #endif
    }
}

/// The folder and the library in it that this device shares, kept over launches. It does not go with the library of this device: one that was
/// lost is filled again from there.
nonisolated struct FolderConnection: Codable, Equatable, Sendable {
    private var bookmark: Data
    let library: String

    init(_ folder: OpenFolder, library: String) throws {
        #if os(macOS)
            bookmark = try folder.url.bookmarkData(options: .withSecurityScope)
        #else
            bookmark = try folder.url.bookmarkData(options: .minimalBookmark)
        #endif
        self.library = library
    }

    /// The folder, and this connection as it is to be stored from now on: a bookmark of a folder that was moved gets old. None when access is
    /// lost.
    func open() -> (OpenFolder, FolderConnection)? {
        var isStale = false
        #if os(macOS)
            let url = try? URL(resolvingBookmarkData: bookmark, options: .withSecurityScope, bookmarkDataIsStale: &isStale)
        #else
            let url = try? URL(resolvingBookmarkData: bookmark, bookmarkDataIsStale: &isStale)
        #endif
        guard let folder = url.flatMap(OpenFolder.init) else { return nil }
        return (folder, isStale ? (try? FolderConnection(folder, library: library)) ?? self : self)
    }

    private static let key = "syncFolder"

    static func stored(in defaults: UserDefaults) -> FolderConnection? {
        defaults.data(forKey: key).flatMap { try? JSONDecoder().decode(Self.self, from: $0) }
    }

    static func store(_ connection: FolderConnection?, in defaults: UserDefaults) {
        defaults.set(connection.flatMap { try? JSONEncoder().encode($0) }, forKey: key)
    }
}
