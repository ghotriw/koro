import Foundation

/// This device's connection to its sync folder: the permission to open it, kept over launches as a bookmark, and the
/// library it belongs to. Choosing a folder connects nothing by itself: the user then creates a library in it or joins
/// the one there.
public final class SyncFolderAccess {
    nonisolated struct Connection: Codable, Equatable {
        var bookmark: Data
        let libraryID: UUID
        /// The generation of the manifest this device published last.
        var generation: UInt64 = 0
    }

    private static let key = "koro.syncFolder"

    private let defaults: UserDefaults
    private let isCopy: (URL) -> Bool
    /// The connected folder, open.
    var folder: SyncFolder? { connected?.folder }
    private var connected: Opened?
    /// The folder picked last, until it is connected. The connected one stays in use meanwhile.
    private var candidate: Opened?

    private struct Opened {
        let folder: SyncFolder
        let isAccessing: Bool

        func close() {
            if isAccessing { folder.root.stopAccessingSecurityScopedResource() }
        }
    }

    public init(
        defaults: UserDefaults = .standard, isCopy: @escaping (URL) -> Bool = SyncFolderAccess.isInsideAppContainer
    ) {
        self.defaults = defaults
        self.isCopy = isCopy
    }

    /// The saved connection. It stays when access is lost, so that only the same library can be connected again.
    private(set) var connection: Connection? {
        get { defaults.data(forKey: Self.key).flatMap { try? JSONDecoder().decode(Connection.self, from: $0) } }
        set { defaults.set(newValue.flatMap { try? JSONEncoder().encode($0) }, forKey: Self.key) }
    }

    /// Opens a folder the user picked, to look for a library in it. `connect` makes it the one in use.
    @discardableResult
    func choose(_ url: URL) throws -> SyncFolder {
        // LiveContainer's old picker fix gives a copy, where everything works and nothing is shared.
        guard !isCopy(url) else { throw SyncFolderError.isCopy }
        let opened = try open(url)
        candidate?.close()
        candidate = opened
        return opened.folder
    }

    /// Remembers the chosen folder as the one this device syncs through. One of another library is let go, and the
    /// folder connected before stays.
    /// - Parameter folder: what `choose` returned; another choice since then ends this one.
    func connect(_ folder: SyncFolder, to library: SyncLibrary) throws {
        guard let candidate, candidate.folder.root == folder.root else { throw SyncFolderError.accessLost }
        let previous = connection
        guard previous == nil || previous?.libraryID == library.libraryID else {
            candidate.close()
            self.candidate = nil
            throw SyncFolderError.otherLibrary
        }
        connection = Connection(
            bookmark: try Self.bookmark(of: candidate.folder.root), libraryID: library.libraryID,
            generation: previous?.generation ?? 0)
        connected?.close()
        connected = candidate
        self.candidate = nil
    }

    /// Lets the picked folder go. The connected one stays.
    func dropChoice() {
        candidate?.close()
        candidate = nil
    }

    /// Opens the connected folder at launch. Nil when none is connected.
    func restore() throws -> SyncFolder? {
        guard var connection else { return nil }
        var isStale = false
        let url: URL
        do {
            #if os(macOS)
                url = try URL(
                    resolvingBookmarkData: connection.bookmark, options: .withSecurityScope,
                    bookmarkDataIsStale: &isStale)
            #else
                url = try URL(resolvingBookmarkData: connection.bookmark, bookmarkDataIsStale: &isStale)
            #endif
        } catch {
            throw SyncFolderError.accessLost
        }
        let opened = try open(url)
        connected?.close()
        connected = opened
        if isStale, let bookmark = try? Self.bookmark(of: url) {
            connection.bookmark = bookmark
            self.connection = connection
        }
        return opened.folder
    }

    func published(generation: UInt64) {
        guard let last = connection?.generation else { return }
        connection?.generation = max(last, generation)
    }

    /// Forgets the folder and leaves its files alone.
    func disconnect() {
        connected?.close()
        connected = nil
        candidate?.close()
        candidate = nil
        connection = nil
    }

    private func open(_ url: URL) throws -> Opened {
        // A bookmark follows a deleted folder into the Trash, where everything still works until it is emptied.
        guard !Self.isInTrash(url) else { throw SyncFolderError.accessLost }
        // False also for a folder that needs no permission, so whether it can be listed decides.
        let started = url.startAccessingSecurityScopedResource()
        guard (try? FileManager.default.contentsOfDirectory(atPath: url.path)) != nil else {
            if started { url.stopAccessingSecurityScopedResource() }
            throw SyncFolderError.accessLost
        }
        return Opened(folder: SyncFolder(root: url), isAccessing: started)
    }

    private static func bookmark(of url: URL) throws -> Data {
        #if os(macOS)
            try url.bookmarkData(options: .withSecurityScope)
        #else
            try url.bookmarkData(options: .minimalBookmark)
        #endif
    }

    nonisolated static func isInTrash(_ url: URL) -> Bool {
        url.resolvingSymlinksInPath().pathComponents.contains { $0 == ".Trash" || $0 == ".Trashes" }
    }

    /// Whether the folder is inside an app's own container, this app's or that of an app hosting it.
    public nonisolated static func isInsideAppContainer(_ url: URL) -> Bool {
        let path = url.resolvingSymlinksInPath().path
        #if os(macOS)
            return path.contains("/Library/Containers/")
        #else
            return path.contains("/Containers/Data/")
        #endif
    }
}
