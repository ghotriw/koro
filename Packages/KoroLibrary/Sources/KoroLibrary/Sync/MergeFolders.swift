import Foundation
import SwiftData

/// Folders with their covers, and a book's reading place.
extension SyncEngine {
    struct PendingCover {
        /// The peer whose record names the cover, and who sends it.
        let deviceID: UUID
        let hash: String
    }

    func processFolderDiff(
        id: UUID, local: Folder?, remote: SyncManifest.FolderItem?, remoteManifest: SyncManifest,
        localTomb: Tombstone?, remoteTomb: SyncManifest.TombstoneRecord?,
        notes: [UUID: [UUID]],
        localFolderMap: inout [UUID: Folder],
        localCoverByHash: [String: String],
        heldFolders: inout Set<UUID>,
        from deviceID: UUID
    ) {
        switch (local, remote, localTomb, remoteTomb) {

        case (let l?, let r?, _, _):
            if Self.winner(r, l) == .remote {
                syncLog(
                    .folder, "Folder \(id) [\(l.name)]: remote newer (v\(r.version) vs local v\(l.version)) → update")
                applyFolderRecord(r, to: l, localCoverByHash: localCoverByHash)
            } else if Self.winner(r, l) == .local {
                syncLog(
                    .folder, "Folder \(id) [\(l.name)]: local newer (v\(l.version) vs remote v\(r.version)) → stays")
            }
            // Asked for whenever a record names it: this sync brought it, or an earlier one ended without the file.
            awaitCover(of: l, from: deviceID, recordHash: r.coverHash)
            l.mergeContinuousPlayback(r.continuousPlayback, updatedAt: r.continuousPlaybackUpdatedAt)
            l.mergeLastEntry(r.lastEntryID, updatedAt: r.lastEntryUpdatedAt)
            l.mergeActivity(r.lastActivityAt)
            l.mergeSpeechSettings(r.speechSettings)
            if r.bookDataHash != l.bookDataHash {
                // A book's data is never merged: it stays as it is here.
                syncLog(.skipped, "Folder \(id) [\(l.name)]: the book's data differs from the peer's — kept as it is")
            }

        case (let l?, nil, _, let rt?):
            if rt.version >= l.version {
                syncLog(
                    .deleted, "Folder \(id) [\(l.name)]: remote tombstone v\(rt.version) ≥ local v\(l.version) → delete"
                )
                // A book was deleted before the merge (`deleteBooksDeleted`), or kept when that failed. This
                // folder is an ordinary one: it is only marked in the context here.
                if !l.hasImportedBook {
                    if isInUse(l, notes: notes) {
                        l.outranksWhenEdited(rt.version)
                        heldFolders.insert(id)
                    } else {
                        deleteFolder(l, deletedBy: remoteManifest)
                    }
                }
            } else {
                syncLog(
                    .folder,
                    "Folder \(id) [\(l.name)]: local v\(l.version) > remote tombstone v\(rt.version) → stays"
                )
            }

        case (nil, let r?, let lt?, _):
            if r.version > lt.version {
                syncLog(
                    .folder,
                    "Folder \(id) [\(r.name)]: remote v\(r.version) > local tombstone v\(lt.version) → insert (resurrect)"
                )
                if r.bookDataHash != nil {
                    stageBook(
                        r, in: remoteManifest, localCoverByHash: localCoverByHash, deviceID: deviceID)
                    return
                }
                context.delete(lt)
                let folder = insertFolder(
                    r, into: context, localFolderMap: &localFolderMap, localCoverByHash: localCoverByHash)
                awaitCover(of: folder, from: deviceID, recordHash: r.coverHash)
            } else {
                syncLog(
                    .skipped,
                    "Folder \(id) [\(r.name)]: SKIPPED — local tombstone v\(lt.version) ≥ remote v\(r.version)")
            }

        case (nil, let r?, nil, _):
            syncLog(.folder, "Folder \(id) [\(r.name)]: new remote → insert")
            if r.bookDataHash != nil {
                stageBook(
                    r, in: remoteManifest, localCoverByHash: localCoverByHash, deviceID: deviceID)
                return
            }
            let folder = insertFolder(
                r, into: context, localFolderMap: &localFolderMap, localCoverByHash: localCoverByHash)
            awaitCover(of: folder, from: deviceID, recordHash: r.coverHash)

        case (_?, nil, _, nil), (nil, nil, _, _):
            break
        }
    }

    /// Deletes an ordinary folder with everything in it. An entry the other device did not know, or knew in an older
    /// version, goes with the folder too: it gets a tombstone of its own version, which the others then take.
    private func deleteFolder(_ folder: Folder, deletedBy remote: SyncManifest) {
        let deleted = Dictionary(remote.tombstones.map { ($0.id, $0.version) }, uniquingKeysWith: max)
        for entry in folder.entries where deleted[entry.id].map({ $0 < entry.version }) ?? true {
            context.insert(Tombstone(id: entry.id, entityType: "entry", version: entry.version))
        }
        DeletionService.remove(folder, in: context, tombstones: false, discard: discardAfterSave)
    }

    private func applyFolderRecord(
        _ r: SyncManifest.FolderItem, to l: Folder, localCoverByHash: [String: String]
    ) {
        l.name = r.name
        l.iconName = r.iconName
        l.sortOrder = r.sortOrder
        l.takeBookMetadata(of: r.record)
        l.version = r.version
        l.observedVersion = max(r.observedVersion, r.version)
        l.updatedAt = r.updatedAt

        l.awaitedCoverHash = nil
        if let peerHash = r.coverHash {
            if l.coverHash != peerHash {
                if let copy = localCoverByHash[peerHash].flatMap(copyOfCover) {
                    // Dedup: reuse a local file with matching hash. Plan §4 step 3.
                    discardCoverAfterSave(l.coverImageName)
                    l.coverImageName = copy
                    l.coverHash = peerHash
                } else {
                    // The cover here stays until the new one arrives.
                    l.awaitedCoverHash = peerHash
                }
            }
        } else {
            // Peer dropped the cover
            discardCoverAfterSave(l.coverImageName)
            l.coverImageName = nil
            l.coverHash = nil
        }
    }

    private func awaitCover(of folder: Folder, from deviceID: UUID, recordHash: String?) {
        guard let hash = folder.awaitedCoverHash, hash == recordHash else { return }
        pendingCovers[folder.id] = PendingCover(deviceID: deviceID, hash: hash)
    }

    func insertFolder(
        _ r: SyncManifest.FolderItem, into context: ModelContext,
        localFolderMap: inout [UUID: Folder],
        localCoverByHash: [String: String]
    ) -> Folder {
        let f = Folder(
            id: r.id,
            name: r.name,
            createdAt: r.createdAt,
            updatedAt: r.updatedAt,
            sortOrder: r.sortOrder,
            coverImageName: nil,
            iconName: r.iconName
        )
        f.version = r.version
        f.observedVersion = max(r.observedVersion, r.version)
        f.continuousPlayback = r.continuousPlayback
        f.continuousPlaybackUpdatedAt = r.continuousPlaybackUpdatedAt
        f.takeBookMetadata(of: r.record)
        f.lastEntryID = r.lastEntryID
        f.lastEntryUpdatedAt = r.lastEntryUpdatedAt
        f.lastActivityAt = r.lastActivityAt
        f.mergeSpeechSettings(r.speechSettings)

        // Cover dedup on insert (plan §4 step 3).
        // Only set coverImageName if the file is already present locally — otherwise wait for
        // applyCover (sendResource). Setting it pointing to a non-existent file confuses SwiftUI:
        // the view renders a placeholder, and when the file later arrives applyCover writes the
        // same filename back, which SwiftData treats as a no-op change → no re-render until next launch.
        if let peerHash = r.coverHash, let copy = localCoverByHash[peerHash].flatMap(copyOfCover) {
            f.coverImageName = copy
            f.coverHash = peerHash
        } else if r.coverHash != nil {
            f.coverImageName = nil
            f.coverHash = nil
            f.awaitedCoverHash = r.coverHash
        } else {
            f.coverImageName = nil
            f.coverHash = nil
        }

        context.insert(f)
        localFolderMap[f.id] = f
        return f
    }

    /// Copies a cover to a file of this device's own naming and returns its name; nil when there is no such file. The
    /// name in a peer's record is of its file, which it may not even have yet.
    private func copyOfCover(_ name: String) -> String? {
        guard let source = CoverImageManager.shared.getURL(for: name) else { return nil }
        let copy = "\(UUID().uuidString).jpg"
        let destination = source.deletingLastPathComponent().appendingPathComponent(copy)
        return (try? FileManager.default.copyItem(at: source, to: destination)).map { copy }
    }

    /// Whether a screen shows the folder or something in it: its deletion then waits (`ItemsInUse`).
    /// - Parameter notes: the ids of the library's notes, by entry.
    func isInUse(_ folder: Folder, notes: [UUID: [UUID]]) -> Bool {
        let entries = folder.entries.map(\.id)
        guard itemsInUse.holdBack([folder.id] + entries + entries.flatMap { notes[$0] ?? [] }) else {
            return false
        }
        syncLog(.waiting, "Folder \(folder.id) [\(folder.name)]: deleted elsewhere, open here — left for later")
        return true
    }

    func receiveCover(of folderId: UUID, at file: URL, hash: String) throws {
        let fm = FileManager.default
        // The cover of a book arriving whole may come before the book: keep it for when the book is in.
        if pendingBooks[folderId] != nil {
            if let previous = pendingBooks[folderId]?.coverFile, previous.url != file {
                try? fm.removeItem(at: previous.url)
            }
            pendingBooks[folderId]?.coverFile = (file, hash)
            return
        }
        defer {
            try? fm.removeItem(at: file)
            pendingCovers.removeValue(forKey: folderId)
        }
        // The folder can have taken another cover since: the user's, or a later record's.
        guard let folder = try folder(folderId), folder.awaitedCoverHash == hash else {
            syncLog(.rejected, "SyncEngine: the cover of folder \(folderId) is not the one awaited — discarded")
            return
        }
        let covers = LibraryFiles.current.covers
        try? fm.createDirectory(at: covers, withIntermediateDirectories: true)
        // A new name: views show the image by its name and would keep the old one.
        let name = "\(UUID().uuidString).jpg"
        try fm.moveItem(at: file, to: covers.appending(path: name))
        discardCoverAfterSave(folder.coverImageName)
        folder.coverImageName = name
        folder.coverHash = hash
        folder.awaitedCoverHash = nil
        try save()
    }

    /// Takes the peer's reading place if it is newer, and tells whose place stays: nothing else in the log does.
    @discardableResult
    func takeReadingPlace(of folder: Folder, _ theirs: BookReadingPlace?) -> Bool {
        let mine = folder.readingPlace
        let isTaken = folder.mergeReadingPlace(theirs)
        if let theirs, theirs != mine {
            func text(_ place: BookReadingPlace?) -> String {
                guard let place else { return "none" }
                let chapter = folder.entries.first { $0.id == place.entryID }?.title ?? "\(place.entryID)"
                return "[\(chapter)] at \(place.offset), \(place.updatedAt.formatted(date: .omitted, time: .standard))"
            }
            syncLog(
                .position,
                "Reading place [\(folder.name)]: \(isTaken ? "taken" : "ours stays") — theirs \(text(theirs)); ours was \(text(mine))"
            )
        }
        return isTaken
    }
}
