import Foundation
import SwiftData

/// Implements the diff/merge algorithm from P2P_SYNC_ARCHITECTURE.md §4.
@MainActor
enum SyncEngine {

    // MARK: - Pending resource tracking

    /// Staged incoming entries — DB is NOT mutated until `isComplete`.
    private static var pendingEntryResources: [UUID: PendingEntry] = [:]

    /// Staged folder covers awaiting arrival.
    /// Folder → the peer sending its cover.
    private static var pendingFolderCovers: [UUID: UUID] = [:]
    /// A book's reading place whose chapter is staged by this sync, by the folder's id: it is merged once the entry is
    /// applied, with the text identity the entry then has.
    private static var pendingReadingPlaces: [UUID: BookReadingPlace] = [:]

    /// Tracks outgoing file transfers per peer.
    private static var inFlightSends: [UUID: Int] = [:]

    /// Tracks total work units (outgoing + incoming resources) and completed units per peer.
    private static var totalWork: [UUID: Int] = [:]
    private static var completedWork: [UUID: Int] = [:]

    private static func updateProgress(for peerUUID: UUID, manager: P2PManager) {
        let total = totalWork[peerUUID] ?? 0
        let completed = completedWork[peerUUID] ?? 0
        if total > 0 && completed < total {
            manager.setPeerState(peerUUID, .transferring(completed: completed, total: total))
        }
    }

    private static func incrementSend(for peerUUID: UUID) {
        inFlightSends[peerUUID, default: 0] += 1
    }

    private static func decrementSend(for peerUUID: UUID, manager: P2PManager) {
        inFlightSends[peerUUID, default: 0] -= 1
        completedWork[peerUUID, default: 0] += 1
        updateProgress(for: peerUUID, manager: manager)
        checkCompletion(for: peerUUID, manager: manager)
    }

    private static func checkCompletion(for peerUUID: UUID, manager: P2PManager) {
        let receiving = pendingEntryResources.count > 0 || pendingFolderCovers.count > 0
        let sending = (inFlightSends[peerUUID] ?? 0) > 0
        if !receiving && !sending {
            totalWork.removeValue(forKey: peerUUID)
            completedWork.removeValue(forKey: peerUUID)
            syncLog(.finished, "SyncEngine: All transfers complete for \(peerUUID). State -> .synced")
            manager.setPeerState(peerUUID, .synced)
        }
    }

    private struct PendingEntry {
        let record: SyncManifest.EntryRecord
        /// The peer whose manifest staged it, and who sends its resources.
        let peerUUID: UUID
        let isInsert: Bool  // true → create new Entry; false → update existing
        let needsBody: Bool
        let needsAudio: Bool
        let needsTokens: Bool

        /// The peer's text edit dropped the audio: remove ours when the entry is applied.
        var removesAudio = false

        var bodyReceived = false
        var audioReceived = false
        var tokensReceived = false
        var bodyText: String = ""
        /// Received audio, staged OUTSIDE Documents until the entry is complete (audio + tokens must swap together).
        var audioLocalURL: URL?
        var tokensData: Data?
        /// Remote notes of this entry, applied together with it in flushIfComplete: their ranges
        /// point into the incoming body, and they must not appear if the entry never arrives.
        var notes: [SyncManifest.NoteRecord] = []

        var isComplete: Bool {
            (!needsBody || bodyReceived) && (!needsAudio || audioReceived) && (!needsTokens || tokensReceived)
        }
    }

    // MARK: - Main merge entry point

    static func merge(
        remote: SyncManifest,
        remotePeerUUID: UUID,
        context: ModelContext,
        manager: P2PManager
    ) {
        syncLog(.merge, "SyncEngine: Starting merge with peer \(remotePeerUUID)")
        // Books do not sync yet (step 5): nothing from the peer reaches them, and none of them is offered to it.
        // A library whose books cannot be told apart is not merged: a guess could touch one.
        guard let books = try? BookExclusion(in: context) else {
            syncLog(.error, "SyncEngine: the library's books could not be read; nothing merged")
            checkCompletion(for: remotePeerUUID, manager: manager)
            return
        }
        let remote = remote.withoutBooks(books)
        let localFolders = ((try? context.fetch(FetchDescriptor<Folder>())) ?? []).filter {
            !books.excludes(folder: $0.id)
        }
        let localEntries = ((try? context.fetch(FetchDescriptor<Entry>())) ?? []).filter {
            !books.excludes(entry: $0.id, folder: $0.folder?.id)
        }
        let localTombstones = (try? context.fetch(FetchDescriptor<Tombstone>())) ?? []

        let remoteFolderTombs = remote.tombstones.filter { $0.entityType == "folder" }.count
        let remoteEntryTombs = remote.tombstones.filter { $0.entityType == "entry" }.count
        let localFolderTombs = localTombstones.filter { $0.entityType == "folder" }.count
        let localEntryTombs = localTombstones.filter { $0.entityType == "entry" }.count
        let remoteNoteTombs = remote.tombstones.filter { $0.entityType == "note" }.count
        let localNoteTombs = localTombstones.filter { $0.entityType == "note" }.count
        syncLog(
            .manifest,
            "Remote manifest: folders=\(remote.folders.count) entries=\(remote.entries.count) notes=\(remote.notes?.count ?? 0) tombstones(folder=\(remoteFolderTombs), entry=\(remoteEntryTombs), note=\(remoteNoteTombs))"
        )
        syncLog(
            .manifest,
            "Local state:     folders=\(localFolders.count) entries=\(localEntries.count) tombstones(folder=\(localFolderTombs), entry=\(localEntryTombs), note=\(localNoteTombs))"
        )

        var localFolderMap = Dictionary(uniqueKeysWithValues: localFolders.map { ($0.id, $0) })
        let localEntryMap = Dictionary(uniqueKeysWithValues: localEntries.map { ($0.id, $0) })
        let localTombstoneMap = Dictionary(uniqueKeysWithValues: localTombstones.map { ($0.id, $0) })

        let remoteFolderMap = Dictionary(uniqueKeysWithValues: remote.folders.map { ($0.id, $0) })
        let remoteEntryMap = Dictionary(uniqueKeysWithValues: remote.entries.map { ($0.id, $0) })
        let remoteTombstoneMap = Dictionary(uniqueKeysWithValues: remote.tombstones.map { ($0.id, $0) })

        // Cover dedup: hashes the peer already has → if our cover hash matches one of theirs, skip the push.
        let peerCoverHashes = Set(remote.folders.compactMap { $0.coverHash })
        // Cover dedup: hashes WE already have locally (any folder, any filename) → if peer's hash matches, reuse.
        let localCoverByHash: [String: String] = Dictionary(
            localFolders.compactMap { f -> (String, String)? in
                guard let h = f.coverHash, let name = f.coverImageName else { return nil }
                return (h, name)
            },
            uniquingKeysWith: { first, _ in first }
        )

        let allFolderIDs = Set(localFolderMap.keys)
            .union(remoteFolderMap.keys)
            .union(localTombstoneMap.filter { $0.value.entityType == "folder" }.keys)
            .union(remoteTombstoneMap.filter { $0.value.entityType == "folder" }.keys)

        let allEntryIDs = Set(localEntryMap.keys)
            .union(remoteEntryMap.keys)
            .union(localTombstoneMap.filter { $0.value.entityType == "entry" }.keys)
            .union(remoteTombstoneMap.filter { $0.value.entityType == "entry" }.keys)

        for id in allFolderIDs {
            processFolderDiff(
                id: id,
                local: localFolderMap[id], remote: remoteFolderMap[id],
                localTomb: localTombstoneMap[id], remoteTomb: remoteTombstoneMap[id],
                context: context,
                localFolderMap: &localFolderMap,
                peerCoverHashes: peerCoverHashes,
                localCoverByHash: localCoverByHash,
                remotePeerUUID: remotePeerUUID, manager: manager
            )
        }

        for id in allEntryIDs {
            processEntryDiff(
                id: id,
                local: localEntryMap[id], remote: remoteEntryMap[id],
                localTomb: localTombstoneMap[id], remoteTomb: remoteTombstoneMap[id],
                context: context,
                localFolderMap: localFolderMap,
                remotePeerUUID: remotePeerUUID, manager: manager
            )
        }

        // A book's reading place — after entries, so that its chapter and the chapter's text identity are the ones
        // this sync brings. Folders inserted here take it too.
        for record in remote.folders {
            guard let folder = localFolderMap[record.id], !folder.isDeleted else { continue }
            if let place = record.readingPlace, pendingEntryResources[place.entryID] != nil {
                pendingReadingPlaces[folder.id] = place
            } else {
                pendingReadingPlaces.removeValue(forKey: folder.id)
                folder.mergeReadingPlace(record.readingPlace)
            }
        }

        // Notes — after entries, so entry deletions (and the notes they take along) have happened
        // and resurrected entries are already staged in pendingEntryResources.
        let localNotes = ((try? context.fetch(FetchDescriptor<Note>())) ?? []).filter {
            !$0.isDeleted && !books.entries.contains($0.entryId)
        }
        let localNoteMap = Dictionary(uniqueKeysWithValues: localNotes.map { ($0.id, $0) })
        let remoteNoteMap = Dictionary(uniqueKeysWithValues: (remote.notes ?? []).map { ($0.id, $0) })
        let allNoteIDs = Set(localNoteMap.keys)
            .union(remoteNoteMap.keys)
            .union(localTombstoneMap.filter { $0.value.entityType == "note" }.keys)
            .union(remoteTombstoneMap.filter { $0.value.entityType == "note" }.keys)

        var entriesWithAppliedNotes: Set<UUID> = []
        for id in allNoteIDs {
            // Entry arriving or getting a new body in this sync → apply its notes with it.
            if let r = remoteNoteMap[id], let p = pendingEntryResources[r.entryId], p.isInsert || p.needsBody {
                syncLog(.note, "Note \(id): deferred until entry \(r.entryId) is flushed")
                pendingEntryResources[r.entryId]?.notes.append(r)
                continue
            }
            if let entryId = processNoteDiff(
                id: id,
                local: localNoteMap[id], remote: remoteNoteMap[id],
                localTomb: localTombstoneMap[id], remoteTomb: remoteTombstoneMap[id],
                context: context
            ) {
                entriesWithAppliedNotes.insert(entryId)
            }
        }
        // Applied notes carry ranges into the peer's body; anchor them to ours (equal bodies → no-op).
        NoteAnchoring.reanchorNotes(ofEntries: entriesWithAppliedNotes, in: context)
        let liveNoteIDs = Set(((try? context.fetch(FetchDescriptor<Note>())) ?? []).filter { !$0.isDeleted }.map(\.id))

        // Tombstone sync
        for rt in remote.tombstones {
            if let lt = localTombstoneMap[rt.id] {
                if rt.version > lt.version {
                    syncLog(
                        .tombstone,
                        "SyncEngine: Updating tombstone \(rt.entityType) \(rt.id) (v\(lt.version) → v\(rt.version))")
                    lt.version = rt.version
                    lt.deletedAt = rt.deletedAt
                }
            } else if rt.entityType == "note" && liveNoteIDs.contains(rt.id) {
                // The note outranked this tombstone (kept or resurrected above) — don't hold both.
                syncLog(.skipped, "SyncEngine: Not importing tombstone for live note \(rt.id)")
            } else if pendingEntryResources[rt.id] == nil {
                // Don't import a tombstone for an id we're currently staging as a resurrection
                syncLog(.tombstone, "SyncEngine: Importing tombstone \(rt.entityType) \(rt.id) v\(rt.version)")
                let t = Tombstone(id: rt.id, entityType: rt.entityType, deletedAt: rt.deletedAt, version: rt.version)
                context.insert(t)
            }
        }

        try? context.save()
        let pendingEntries = pendingEntryResources.count
        let pendingCovers = pendingFolderCovers.count
        let outgoing = inFlightSends[remotePeerUUID] ?? 0

        var incomingCount = pendingCovers
        for p in pendingEntryResources.values {
            if p.needsBody { incomingCount += 1 }
            if p.needsAudio { incomingCount += 1 }
            if p.needsTokens { incomingCount += 1 }
        }

        let total = outgoing + incomingCount
        totalWork[remotePeerUUID] = total
        completedWork[remotePeerUUID] = 0
        if total > 0 {
            manager.setPeerState(remotePeerUUID, .transferring(completed: 0, total: total))
        }

        syncLog(
            .summary,
            "SyncEngine: Merge done. pendingEntries=\(pendingEntries) pendingCovers=\(pendingCovers) outgoingSends=\(outgoing) totalItems=\(total)"
        )
        checkCompletion(for: remotePeerUUID, manager: manager)
    }

    // MARK: - Folder diff

    private static func processFolderDiff(
        id: UUID, local: Folder?, remote: SyncManifest.FolderRecord?,
        localTomb: Tombstone?, remoteTomb: SyncManifest.TombstoneRecord?,
        context: ModelContext,
        localFolderMap: inout [UUID: Folder],
        peerCoverHashes: Set<String>,
        localCoverByHash: [String: String],
        remotePeerUUID: UUID, manager: P2PManager
    ) {
        switch (local, remote, localTomb, remoteTomb) {

        case (let l?, let r?, _, _):
            if r.version > l.version || (r.version == l.version && r.updatedAt > l.updatedAt) {
                syncLog(
                    .folder, "Folder \(id) [\(l.name)]: remote newer (v\(r.version) vs local v\(l.version)) → update")
                if applyFolderRecord(r, to: l, localCoverByHash: localCoverByHash) {
                    pendingFolderCovers[id] = remotePeerUUID
                }
            } else if l.version > r.version || (l.version == r.version && l.updatedAt > r.updatedAt) {
                syncLog(.folder, "Folder \(id) [\(l.name)]: local newer (v\(l.version) vs remote v\(r.version)) → push")
                pushFolder(
                    l, remote: r, peerCoverHashes: peerCoverHashes,
                    peerUUID: remotePeerUUID, manager: manager)
            } else {
                syncLog(.folder, "Folder \(id) [\(l.name)]: in sync (v\(l.version))")
            }
            l.mergeContinuousPlayback(r.continuousPlayback, updatedAt: r.continuousPlaybackUpdatedAt)
            l.mergeLastEntry(r.lastEntryID, updatedAt: r.lastEntryUpdatedAt)

        case (let l?, nil, _, let rt?):
            if rt.version > l.version {
                syncLog(
                    .deleted, "Folder \(id) [\(l.name)]: remote tombstone v\(rt.version) > local v\(l.version) → delete"
                )
                // Books never reach a merge, so this folder is an ordinary one and nothing is saved here.
                try? DeletionService.delete(l, in: context)
            } else {
                syncLog(
                    .folder,
                    "Folder \(id) [\(l.name)]: local v\(l.version) ≥ remote tombstone v\(rt.version) → push (resurrect)"
                )
                pushFolder(
                    l, remote: nil, peerCoverHashes: peerCoverHashes,
                    peerUUID: remotePeerUUID, manager: manager)
            }

        case (nil, let r?, let lt?, _):
            if r.version > lt.version {
                context.delete(lt)
                syncLog(
                    .folder,
                    "Folder \(id) [\(r.name)]: remote v\(r.version) > local tombstone v\(lt.version) → insert (resurrect)"
                )
                if insertFolder(
                    r, context: context, localFolderMap: &localFolderMap, localCoverByHash: localCoverByHash)
                {
                    pendingFolderCovers[id] = remotePeerUUID
                }
            } else {
                syncLog(
                    .skipped,
                    "Folder \(id) [\(r.name)]: SKIPPED — local tombstone v\(lt.version) ≥ remote v\(r.version)")
            }

        case (nil, let r?, nil, _):
            syncLog(.folder, "Folder \(id) [\(r.name)]: new remote → insert")
            if insertFolder(r, context: context, localFolderMap: &localFolderMap, localCoverByHash: localCoverByHash) {
                pendingFolderCovers[id] = remotePeerUUID
            }

        case (let l?, nil, _, nil):
            syncLog(.folder, "Folder \(id) [\(l.name)]: missing on remote, no tombstone → push")
            pushFolder(
                l, remote: nil, peerCoverHashes: peerCoverHashes,
                peerUUID: remotePeerUUID, manager: manager)

        case (nil, nil, _, _):
            break
        }
    }

    private static func applyFolderRecord(
        _ r: SyncManifest.FolderRecord, to l: Folder, localCoverByHash: [String: String]
    ) -> Bool {
        l.name = r.name
        l.iconName = r.iconName
        l.sortOrder = r.sortOrder
        applyBookMetadata(r, to: l)
        l.version = r.version
        l.observedVersion = max(r.observedVersion, r.version)
        l.updatedAt = r.updatedAt

        var waitingForCover = false
        if let peerHash = r.coverHash {
            if l.coverHash != peerHash {
                if let existingName = localCoverByHash[peerHash] {
                    // Dedup: reuse a local file with matching hash. Plan §4 step 3.
                    duplicateCoverFile(fromName: existingName, toName: r.coverImageName)
                    l.coverImageName = r.coverImageName
                    l.coverHash = peerHash
                } else {
                    // peer will push the cover via sendResource → applyCover
                    waitingForCover = true
                }
            }
        } else {
            // Peer dropped the cover
            if let oldName = l.coverImageName {
                CoverImageManager.shared.deleteImage(named: oldName)
            }
            l.coverImageName = nil
            l.coverHash = nil
        }
        return waitingForCover
    }

    /// The folder's descriptive fields, which follow the folder's version like its name.
    private static func applyBookMetadata(_ r: SyncManifest.FolderRecord, to f: Folder) {
        f.kind = r.kind
        f.credits = r.credits
        f.language = r.language
        f.folderDescription = r.folderDescription
    }

    private static func insertFolder(
        _ r: SyncManifest.FolderRecord, context: ModelContext,
        localFolderMap: inout [UUID: Folder],
        localCoverByHash: [String: String]
    ) -> Bool {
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
        applyBookMetadata(r, to: f)
        f.lastEntryID = r.lastEntryID
        f.lastEntryUpdatedAt = r.lastEntryUpdatedAt

        // Cover dedup on insert (plan §4 step 3).
        // Only set coverImageName if the file is already present locally — otherwise wait for
        // applyCover (sendResource). Setting it pointing to a non-existent file confuses SwiftUI:
        // the view renders a placeholder, and when the file later arrives applyCover writes the
        // same filename back, which SwiftData treats as a no-op change → no re-render until next launch.
        var waitingForCover = false
        if let peerHash = r.coverHash, let existingName = localCoverByHash[peerHash] {
            duplicateCoverFile(fromName: existingName, toName: r.coverImageName)
            f.coverImageName = r.coverImageName
            f.coverHash = peerHash
        } else if r.coverHash != nil {
            f.coverImageName = nil
            f.coverHash = nil
            waitingForCover = true
        } else {
            f.coverImageName = nil
            f.coverHash = nil
        }

        context.insert(f)
        localFolderMap[f.id] = f
        return waitingForCover
    }

    private static func duplicateCoverFile(fromName: String, toName: String?) {
        guard let toName = toName, toName != fromName else { return }
        let fm = FileManager.default
        let docs = fm.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let coversDir = docs.appendingPathComponent("Covers")
        try? fm.createDirectory(at: coversDir, withIntermediateDirectories: true)
        let src = coversDir.appendingPathComponent(fromName)
        let dst = coversDir.appendingPathComponent(toName)
        guard fm.fileExists(atPath: src.path), !fm.fileExists(atPath: dst.path) else { return }
        try? fm.copyItem(at: src, to: dst)
    }

    // MARK: - Entry diff

    private static func processEntryDiff(
        id: UUID, local: Entry?, remote: SyncManifest.EntryRecord?,
        localTomb: Tombstone?, remoteTomb: SyncManifest.TombstoneRecord?,
        context: ModelContext,
        localFolderMap: [UUID: Folder],
        remotePeerUUID: UUID, manager: P2PManager
    ) {
        switch (local, remote, localTomb, remoteTomb) {

        case (let l?, let r?, _, _):
            if r.version > l.version || (r.version == l.version && r.updatedAt > l.updatedAt) {
                syncLog(
                    .entry,
                    "Entry \(id) [\(l.title)]: remote newer (v\(r.version) vs local v\(l.version)) → stage update")
                stageOrApplyUpdate(r, existing: l, localFolderMap: localFolderMap, peerUUID: remotePeerUUID)
            } else if l.version > r.version || (l.version == r.version && l.updatedAt > r.updatedAt) {
                syncLog(.entry, "Entry \(id) [\(l.title)]: local newer (v\(l.version) vs remote v\(r.version)) → push")
                pushEntry(l, remote: r, peerUUID: remotePeerUUID, manager: manager)
            } else {
                syncLog(.entry, "Entry \(id) [\(l.title)]: in sync (v\(l.version))")
            }
            mergePosition(remote: r, local: l)
            // A staged update has not touched the entry yet, so its audio, timings and text still agree.
            l.keepPlaceAsText()
            l.mergeFinished(at: r.finishedAt, updatedAt: r.finishedUpdatedAt)

        case (let l?, nil, _, let rt?):
            if rt.version > l.version {
                syncLog(
                    .deleted, "Entry \(id) [\(l.title)]: remote tombstone v\(rt.version) > local v\(l.version) → delete"
                )
                DeletionService.delete(l, in: context)
            } else {
                syncLog(
                    .entry,
                    "Entry \(id) [\(l.title)]: local v\(l.version) ≥ remote tombstone v\(rt.version) → push (resurrect)"
                )
                pushEntry(l, remote: nil, peerUUID: remotePeerUUID, manager: manager)
            }

        case (nil, let r?, let lt?, _):
            if r.version > lt.version {
                syncLog(
                    .entry,
                    "Entry \(id) [\(r.title)]: remote v\(r.version) > local tombstone v\(lt.version) → stage insert (resurrect)"
                )
                stageInsert(r, peerUUID: remotePeerUUID)
            } else {
                syncLog(
                    .skipped,
                    "Entry \(id) [\(r.title)]: SKIPPED — local tombstone v\(lt.version) ≥ remote v\(r.version)")
            }

        case (nil, let r?, nil, _):
            syncLog(.entry, "Entry \(id) [\(r.title)]: new remote → stage insert")
            stageInsert(r, peerUUID: remotePeerUUID)

        case (let l?, nil, _, nil):
            syncLog(.entry, "Entry \(id) [\(l.title)]: missing on remote, no tombstone → push")
            pushEntry(l, remote: nil, peerUUID: remotePeerUUID, manager: manager)

        case (nil, nil, _, _):
            // Both sides absent or tombstone-only — handled in tombstone sync loop
            break
        }
    }

    /// Stage an update: defer metadata write until all required resources arrive.
    /// If no resources are needed, apply immediately.
    /// Registers a pending entry, discarding any audio staged by a previous pending record for the same id.
    private static func setPending(_ p: PendingEntry) {
        discardPending(entryId: p.record.id)
        pendingEntryResources[p.record.id] = p
    }

    private static func discardPending(entryId: UUID) {
        if let staged = pendingEntryResources[entryId]?.audioLocalURL {
            try? FileManager.default.removeItem(at: staged)
        }
        pendingEntryResources.removeValue(forKey: entryId)
        pendingReadingPlaces = pendingReadingPlaces.filter { $0.value.entryID != entryId }
    }

    private static func stageOrApplyUpdate(
        _ r: SyncManifest.EntryRecord, existing l: Entry, localFolderMap: [UUID: Folder], peerUUID: UUID
    ) {
        adoptTimingsIdentity(of: r, in: l)
        let needsBody = (l.bodyHash != r.bodyHash)
        // A text edit drops generated audio (`EntryView.invalidateAudio`): no hash and no size. Take that as
        // removal rather than waiting for audio that will never come. Fresh audio whose hash is still being
        // computed already has its size, and is fetched as usual.
        let removesAudio = needsBody && r.audioHash == nil && r.fileSize == nil && l.audioFileURL != nil
        let needsAudio = !removesAudio && hashesDisagree(localHash: l.audioHash, remoteHash: r.audioHash)

        let needsTokens =
            r.tokensHash.map { $0 != l.tokensHash }
            ?? (needsAudio || (needsBody && r.importedAudio == true))

        if !needsBody && !needsAudio && !needsTokens {
            applyEntryMetadata(r, to: l, localFolderMap: localFolderMap)
            return
        }
        setPending(
            PendingEntry(
                record: r,
                peerUUID: peerUUID,
                isInsert: false,
                needsBody: needsBody,
                needsAudio: needsAudio,
                needsTokens: needsTokens,
                removesAudio: removesAudio
            ))
    }

    /// The same timings bytes under another identity: the peer re-named them (a text edit that kept their words, or
    /// the audio hash that was pending) and nothing else about them changed, so no transfer is needed. The
    /// identity describes the bytes, so it is taken whole, and only when the peer knows all of it: an unknown or
    /// pending identity never replaces a known one.
    private static func adoptTimingsIdentity(of r: SyncManifest.EntryRecord, in l: Entry) {
        guard let hash = r.tokensHash, hash == l.tokensHash, hash != FileHashing.emptyHash,
            let version = r.tokensProjectionVersion, let text = r.tokensTextHash,
            let audio = r.tokensAudioHash, audio != Entry.pendingTimingsAudio,
            l.tokensProjectionVersion != version || l.tokensTextHash != text || l.tokensAudioHash != audio
        else { return }
        l.tokensProjectionVersion = version
        l.tokensTextHash = text
        l.tokensAudioHash = audio
    }

    private static func stageInsert(_ r: SyncManifest.EntryRecord, peerUUID: UUID) {
        setPending(
            PendingEntry(
                record: r,
                peerUUID: peerUUID,
                isInsert: true,
                needsBody: true,
                needsAudio: r.audioHash != nil,
                needsTokens: r.tokensHash.map { $0 != FileHashing.emptyHash } ?? (r.audioHash != nil)
            ))
    }

    private static func applyEntryMetadata(_ r: SyncManifest.EntryRecord, to l: Entry, localFolderMap: [UUID: Folder]) {
        l.title = r.title
        l.sortOrder = r.sortOrder
        l.version = r.version
        l.observedVersion = max(r.observedVersion, r.version)
        l.updatedAt = r.updatedAt
        l.audioHash = r.audioHash
        if let imported = r.importedAudio { l.importedAudio = imported }
        l.fileSize = r.fileSize
        l.bodyHash = r.bodyHash
        applyContentFields(r, to: l)
        l.folder = r.folderId.flatMap { localFolderMap[$0] }
    }

    /// The content kind, the progress length and the text identity fields of the record. The document and the word
    /// timings arrive as resources.
    private static func applyContentFields(_ r: SyncManifest.EntryRecord, to l: Entry) {
        l.contentKind = r.contentKind
        l.documentHash = r.documentHash
        l.renderedTextLength = r.renderedTextLength
        l.isPrimary = r.isPrimary
        // A Markdown entry's identity is that of the text this device holds: `replaceBody` and
        // `recordBodyIdentity` set it. Only a document, which this device does not project itself, takes the
        // peer's.
        if r.contentKind != .markdown {
            l.projectionVersion = r.projectionVersion
            l.renderedTextHash = r.renderedTextHash
        }
        // The identities of the position and of the timings are not here: each is taken with the value it
        // describes (`position(of:)` and `Entry.setTimings`), which merge on their own terms.
    }

    /// The peer's position.
    private static func position(of r: SyncManifest.EntryRecord) -> ReadingPosition {
        ReadingPosition(
            textOffset: r.textOffset, textOffsetUpdatedAt: r.textOffsetUpdatedAt, seconds: r.lastPosition,
            secondsUpdatedAt: r.lastPositionUpdatedAt,
            audioHash: r.lastPosition == nil
                ? nil
                : ReadingPosition.audioHash(ofPeerPosition: r.lastPositionAudioHash, recordHash: r.audioHash),
            textProjectionVersion: r.textOffsetProjectionVersion, textHash: r.textOffsetTextHash)
    }

    private static func mergePosition(remote: SyncManifest.EntryRecord, local: Entry) {
        let before = local.position
        // The peer's offset applies only to the text identity it was made in.
        let remotePosition = position(of: remote)
        local.position.merge(
            remotePosition, takesText: remotePosition.fits(local.textIdentity), audioHash: local.audioHash)
        guard local.position != before else { return }
        syncLog(.position, "Position \(local.id) [\(local.title)]: \(before) → \(local.position)")
    }

    // MARK: - Note diff

    /// Notes need no resource transfer: the remote record is the whole note, so it's applied directly.
    /// When the local copy is newer nothing is sent — the peer applies it from our manifest.
    /// Returns the note's entry id when a remote record was applied or inserted.
    private static func processNoteDiff(
        id: UUID, local: Note?, remote: SyncManifest.NoteRecord?,
        localTomb: Tombstone?, remoteTomb: SyncManifest.TombstoneRecord?,
        context: ModelContext
    ) -> UUID? {
        switch (local, remote, localTomb, remoteTomb) {

        case (let l?, let r?, _, _):
            if r.version > l.version || (r.version == l.version && r.updatedAt > l.updatedAt) {
                syncLog(.note, "Note \(id): remote newer (v\(r.version) vs local v\(l.version)) → update")
                applyNoteRecord(r, to: l)
                return r.entryId
            }

        case (let l?, nil, _, let rt?):
            if rt.version > l.version {
                syncLog(.deleted, "Note \(id): remote tombstone v\(rt.version) > local v\(l.version) → delete")
                DeletionService.delete(l, in: context)
            }

        case (nil, let r?, let lt?, _):
            if r.version > lt.version {
                syncLog(.note, "Note \(id): remote v\(r.version) > local tombstone v\(lt.version) → insert (resurrect)")
                // Drop the tombstone only if the note really comes back; otherwise the deletion is kept.
                if insertNote(r, context: context) {
                    context.delete(lt)
                    return r.entryId
                }
            } else {
                syncLog(.skipped, "Note \(id): SKIPPED — local tombstone v\(lt.version) ≥ remote v\(r.version)")
            }

        case (nil, let r?, nil, _):
            if insertNote(r, context: context) {
                return r.entryId
            }

        case (_?, nil, _, nil), (nil, nil, _, _):
            break
        }
        return nil
    }

    /// Inserts a remote note only if its entry exists locally. Notes of entries arriving in this sync
    /// are deferred (`PendingEntry.notes`); anything else would be an orphan (entry deleted here,
    /// or its tombstone already vacuumed). Checks the context, so entries deleted earlier in this
    /// same merge count as gone.
    @discardableResult
    private static func insertNote(_ r: SyncManifest.NoteRecord, context: ModelContext) -> Bool {
        let entryId = r.entryId
        let entryDesc = FetchDescriptor<Entry>(predicate: #Predicate { $0.id == entryId })
        guard ((try? context.fetch(entryDesc)) ?? []).contains(where: { !$0.isDeleted }) else {
            syncLog(.skipped, "Note \(r.id): SKIPPED — its entry \(entryId) doesn't exist locally")
            return false
        }
        syncLog(.note, "Note \(r.id): new remote → insert")
        let note = Note(
            id: r.id, entryId: r.entryId, quote: r.quote, comment: r.comment,
            range: NSRange(location: r.rangeLocation, length: r.rangeLength),
            createdAt: r.createdAt, updatedAt: r.updatedAt)
        note.projectionVersion = r.projectionVersion
        note.renderedTextHash = r.renderedTextHash
        note.version = r.version
        note.observedVersion = max(r.observedVersion, r.version)
        context.insert(note)
        return true
    }

    /// Applies notes deferred until their entry was flushed, with the same rules as processNoteDiff
    /// against the current local state.
    private static func applyDeferredNotes(_ records: [SyncManifest.NoteRecord], context: ModelContext) {
        for r in records {
            let noteId = r.id
            let noteDesc = FetchDescriptor<Note>(predicate: #Predicate { $0.id == noteId })
            if let l = ((try? context.fetch(noteDesc)) ?? []).first(where: { !$0.isDeleted }) {
                if r.version > l.version || (r.version == l.version && r.updatedAt > l.updatedAt) {
                    applyNoteRecord(r, to: l)
                }
                continue
            }
            let tombDesc = FetchDescriptor<Tombstone>(predicate: #Predicate { $0.id == noteId })
            if let lt = try? context.fetch(tombDesc).first {
                guard r.version > lt.version else {
                    syncLog(.skipped, "Note \(noteId): SKIPPED — local tombstone v\(lt.version) ≥ remote v\(r.version)")
                    continue
                }
                if insertNote(r, context: context) { context.delete(lt) }
            } else {
                insertNote(r, context: context)
            }
        }
    }

    private static func applyNoteRecord(_ r: SyncManifest.NoteRecord, to l: Note) {
        l.entryId = r.entryId
        l.quote = r.quote
        l.comment = r.comment
        l.rangeLocation = r.rangeLocation
        l.rangeLength = r.rangeLength
        l.projectionVersion = r.projectionVersion
        l.renderedTextHash = r.renderedTextHash
        l.updatedAt = r.updatedAt
        l.version = r.version
        l.observedVersion = max(r.observedVersion, r.version)
    }

    // MARK: - Push helpers (what WE send TO peer)

    private static func pushFolder(
        _ folder: Folder, remote: SyncManifest.FolderRecord?,
        peerCoverHashes: Set<String>,
        peerUUID: UUID, manager: P2PManager
    ) {
        guard hashesDisagree(localHash: folder.coverHash, remoteHash: remote?.coverHash) else {
            syncLog(.skipped, "pushFolder \(folder.id) [\(folder.name)]: cover hashes match — skip")
            return
        }
        guard let name = folder.coverImageName, let hash = folder.coverHash else {
            syncLog(.skipped, "pushFolder \(folder.id) [\(folder.name)]: no local cover — skip")
            // A hash without a file: the peer would wait for this cover.
            if folder.coverHash != nil {
                sendUnavailable("cover:\(folder.id.uuidString)", peerUUID: peerUUID, manager: manager)
            }
            return
        }
        // Plan §4 step 3: skip push if peer already has any folder with same coverHash
        if peerCoverHashes.contains(hash) {
            syncLog(.skipped, "pushFolder \(folder.id) [\(folder.name)]: peer already has cover hash — skip (dedup)")
            return
        }

        let fm = FileManager.default
        let docs = fm.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let coverURL = docs.appendingPathComponent("Covers/\(name)")
        guard fm.fileExists(atPath: coverURL.path) else {
            syncLog(
                .warning,
                "pushFolder \(folder.id) [\(folder.name)]: cover file missing on disk at \(coverURL.lastPathComponent)"
            )
            sendUnavailable("cover:\(folder.id.uuidString)", peerUUID: peerUUID, manager: manager)
            return
        }
        let resourceName = "cover:\(folder.id.uuidString)"

        incrementSend(for: peerUUID)
        syncLog(.sent, "SyncEngine: Sending cover resource \(resourceName)")
        manager.sendResource(at: coverURL, withName: resourceName, to: peerUUID) { err in
            Task { @MainActor in
                if let err = err { syncLog(.error, "SyncEngine: Send cover error: \(err)") }
                decrementSend(for: peerUUID, manager: manager)
            }
        }
    }

    private static func pushEntry(
        _ entry: Entry, remote: SyncManifest.EntryRecord?,
        peerUUID: UUID, manager: P2PManager
    ) {
        let fm = FileManager.default
        let docs = fm.urls(for: .documentDirectory, in: .userDomainMask)[0]

        // Body — push if peer is missing the entry entirely, or if hashes disagree.
        // (Plan §2: heavy data on demand. nil-vs-nil "match" must not skip when peer is missing the entry.)
        let bodyNeeded = (remote == nil) || (entry.bodyHash != remote?.bodyHash)
        if !bodyNeeded {
            syncLog(.skipped, "pushEntry \(entry.id) [\(entry.title)]: body hash matches — skip body")
        }
        if bodyNeeded {
            let bodyData = Data(entry.body.utf8)
            let bodyName = "body:\(entry.id.uuidString)"

            incrementSend(for: peerUUID)
            syncLog(.sent, "SyncEngine: Sending body resource \(bodyName)")
            manager.sendResource(data: bodyData, withName: bodyName, to: peerUUID) { err in
                Task { @MainActor in
                    if let err = err { syncLog(.error, "SyncEngine: Send body error: \(err)") }
                    decrementSend(for: peerUUID, manager: manager)
                }
            }
        }

        // Audio/tokens — same correction: if peer is missing the entry, always push (don't be fooled by nil==nil).
        let audioNeeded = (remote == nil) || hashesDisagree(localHash: entry.audioHash, remoteHash: remote?.audioHash)
        if !audioNeeded {
            syncLog(.skipped, "pushEntry \(entry.id) [\(entry.title)]: audio hash matches — skip audio")
        }
        if audioNeeded {
            let resolvedAudio = entry.audioFileURL.map { docs.appendingPathComponent($0.lastPathComponent) }
            if entry.audioFileURL == nil {
                syncLog(.skipped, "pushEntry \(entry.id) [\(entry.title)]: no local audio — skip audio/tokens")
            } else if let resolvedAudio, !fm.fileExists(atPath: resolvedAudio.path) {
                syncLog(
                    .warning,
                    "pushEntry \(entry.id) [\(entry.title)]: audio file missing on disk at \(resolvedAudio.lastPathComponent)"
                )
            }
            // One decision: if the file goes missing after it, the snapshot failure reports it instead.
            if let audioFile = resolvedAudio.flatMap({ fm.fileExists(atPath: $0.path) ? $0 : nil }) {
                let resName = "audio:\(entry.id.uuidString)"
                incrementSend(for: peerUUID)
                syncLog(.sent, "SyncEngine: Sending audio resource \(resName)")
                manager.sendResource(at: audioFile, withName: resName, to: peerUUID) { err in
                    Task { @MainActor in
                        if let err = err { syncLog(.error, "SyncEngine: Send audio error: \(err)") }
                        decrementSend(for: peerUUID, manager: manager)
                    }
                }
            } else if remote != nil || entry.audioHash != nil {
                // The peer waits for audio when the hashes differ; for a new entry, only if it has a hash.
                // No file to send (audio dropped after a text edit, or lost), so tell it.
                sendUnavailable("audio:\(entry.id.uuidString)", peerUUID: peerUUID, manager: manager)
            }

        }
        // Text edits can move highlights without changing the recording.
        // The hash says whether they differ; the content is loaded only when they are sent.
        let hasTokens = entry.tokensHash != FileHashing.emptyHash
        let tokensNeeded =
            remote?.tokensHash.map { $0 != entry.tokensHash }
            ?? (remote == nil ? hasTokens : audioNeeded || (bodyNeeded && entry.preservesAudioOnEdit))
        if tokensNeeded {
            let tokensData = entry.tokens ?? Data()
            let resName = "tokens:\(entry.id.uuidString)"
            incrementSend(for: peerUUID)
            syncLog(.sent, "SyncEngine: Sending tokens resource \(resName)")
            manager.sendResource(data: tokensData, withName: resName, to: peerUUID) { err in
                Task { @MainActor in
                    if let err = err { syncLog(.error, "SyncEngine: Send tokens error: \(err)") }
                    decrementSend(for: peerUUID, manager: manager)
                }
            }
        }
    }

    /// Tells the peer a resource it may be waiting for will not come; see `PeerConnection.unavailableFrame`.
    private static func sendUnavailable(_ resourceName: String, peerUUID: UUID, manager: P2PManager) {
        // An older peer would ignore it and keep waiting for this resource, as it always has.
        guard manager.peerSupportsUnavailable(peerUUID) else {
            syncLog(
                .waiting, "SyncEngine: \(peerUUID) cannot be told \(resourceName) is unavailable — it will keep waiting"
            )
            return
        }
        incrementSend(for: peerUUID)
        syncLog(.sent, "SyncEngine: Sending unavailable:\(resourceName)")
        manager.sendResource(data: Data(), withName: "unavailable:\(resourceName)", to: peerUUID) { err in
            Task { @MainActor in
                if let err = err { syncLog(.error, "SyncEngine: Send unavailable error: \(err)") }
                decrementSend(for: peerUUID, manager: manager)
            }
        }
    }

    // MARK: - Receive resources

    static func handleReceivedResource(
        name: String,
        at tempURL: URL,
        fromPeerUUID: UUID,
        context: ModelContext,
        manager: P2PManager
    ) {
        let fm = FileManager.default
        let parts = name.split(separator: ":", maxSplits: 1).map(String.init)
        guard parts.count == 2 else { return }
        let type = parts[0]
        let idStr = parts[1]
        syncLog(.received, "SyncEngine: Received resource \(type) for ID \(idStr) from \(fromPeerUUID)")

        switch type {
        case "body":
            guard let entryId = UUID(uuidString: idStr) else { return }
            let text = (try? String(contentsOf: tempURL, encoding: .utf8)) ?? ""
            try? fm.removeItem(at: tempURL)
            pendingEntryResources[entryId]?.bodyReceived = true
            pendingEntryResources[entryId]?.bodyText = text
            flushIfComplete(entryId: entryId, context: context, manager: manager, fromPeerUUID: fromPeerUUID)

        case "audio":
            guard let entryId = UUID(uuidString: idStr) else {
                try? fm.removeItem(at: tempURL)
                return
            }
            // Accept audio only for an entry we requested; otherwise a peer could overwrite any local file.
            guard pendingEntryResources[entryId]?.needsAudio == true else {
                syncLog(.rejected, "Unrequested audio for \(entryId) from \(fromPeerUUID) — discarded")
                try? fm.removeItem(at: tempURL)
                return
            }
            // Stage the file where it was received; Documents/<id>.m4a is only touched in flushIfComplete.
            if let previous = pendingEntryResources[entryId]?.audioLocalURL, previous != tempURL {
                try? fm.removeItem(at: previous)
            }
            pendingEntryResources[entryId]?.audioReceived = true
            pendingEntryResources[entryId]?.audioLocalURL = tempURL
            flushIfComplete(entryId: entryId, context: context, manager: manager, fromPeerUUID: fromPeerUUID)

        case "tokens":
            guard let entryId = UUID(uuidString: idStr) else { return }
            defer { try? fm.removeItem(at: tempURL) }
            guard let pending = pendingEntryResources[entryId], pending.needsTokens else { return }
            guard let tokensData = try? Data(contentsOf: tempURL),
                pending.record.tokensHash.map({ $0 == FileHashing.sha256(data: tokensData) }) ?? true
            else {
                discardPending(entryId: entryId)
                checkCompletion(for: fromPeerUUID, manager: manager)
                return
            }
            pendingEntryResources[entryId]?.tokensReceived = true
            pendingEntryResources[entryId]?.tokensData = tokensData.isEmpty ? nil : tokensData
            flushIfComplete(entryId: entryId, context: context, manager: manager, fromPeerUUID: fromPeerUUID)

        case "cover":
            guard let folderId = UUID(uuidString: idStr) else { return }
            applyCover(
                folderId: folderId, tempURL: tempURL, context: context, fromPeerUUID: fromPeerUUID, manager: manager)

        case "unavailable":
            // The peer has no file for something we may be waiting for. Stop waiting and keep what we have;
            // the next sync asks again. Only a resource we are still waiting for counts.
            try? fm.removeItem(at: tempURL)
            let target = idStr.split(separator: ":", maxSplits: 1).map(String.init)
            guard target.count == 2, let id = UUID(uuidString: target[1]) else { return }
            // Only from the peer supplying it: another peer may be sending the same resource.
            if target[0] == "audio", let pending = pendingEntryResources[id], pending.peerUUID == fromPeerUUID,
                pending.needsAudio, !pending.audioReceived
            {
                syncLog(.warning, "SyncEngine: \(fromPeerUUID) has no audio for \(id) — entry left as it is")
                discardPending(entryId: id)
            } else if target[0] == "cover", pendingFolderCovers[id] == fromPeerUUID {
                // The folder already took the peer's version, so the cover is not asked for again until the
                // folder changes. Lowering the version to force a retry would let stale tombstones win.
                syncLog(.warning, "SyncEngine: \(fromPeerUUID) has no cover for folder \(id) — cover left as it is")
                pendingFolderCovers.removeValue(forKey: id)
            } else {
                return
            }
            checkCompletion(for: fromPeerUUID, manager: manager)

        default:
            try? fm.removeItem(at: tempURL)
            return
        }

        completedWork[fromPeerUUID, default: 0] += 1
        updateProgress(for: fromPeerUUID, manager: manager)
    }

    // MARK: - Atomic apply for entries

    private static func flushIfComplete(entryId: UUID, context: ModelContext, manager: P2PManager, fromPeerUUID: UUID) {
        guard let pending = pendingEntryResources[entryId] else { return }
        guard pending.isComplete else {
            syncLog(.waiting, "SyncEngine: Entry \(entryId) waiting for more resources...")
            return
        }
        syncLog(.completed, "SyncEngine: Entry \(entryId) resources complete, flushing to DB")
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let r = pending.record

        // Update path: resolve the local entry first. If it was deleted locally meanwhile, bail out
        // before any file is installed (otherwise Documents/<id>.m4a would be left orphaned).
        // An insert whose entry appeared meanwhile (a backup restore) would overwrite it; the next merge
        // compares the two as usual.
        let desc = FetchDescriptor<Entry>(predicate: #Predicate { $0.id == entryId })
        let existingEntry = try? context.fetch(desc).first
        guard pending.isInsert == (existingEntry == nil) else {
            discardPending(entryId: entryId)
            checkCompletion(for: fromPeerUUID, manager: manager)
            return
        }

        // All-or-nothing: audio is installed before the DB is touched. If that fails, leave the entry
        // (and its version) untouched so the next merge sees "remote newer"/"new remote" and retries.
        var staged: (file: URL, destination: URL, hash: String)?
        if pending.needsAudio {
            guard let file = pending.audioLocalURL else {
                discardPending(entryId: entryId)
                checkCompletion(for: fromPeerUUID, manager: manager)
                return
            }
            // Hashing blocks the main actor, so a new entry takes the sender's hash; replaced audio is
            // hashed, since a peer may still be sending the hash of its previous audio.
            guard let hash = pending.isInsert ? r.audioHash : (try? FileHashing.sha256(url: file)) ?? r.audioHash
            else {
                discardPending(entryId: entryId)
                checkCompletion(for: fromPeerUUID, manager: manager)
                return
            }
            staged = (file, docs.appendingPathComponent("\(entryId.uuidString).m4a"), hash)
        }

        let entry: Entry
        let apply: (Entry) -> Void
        if pending.isInsert {
            entry = Entry(
                id: r.id,
                title: r.title,
                body: pending.bodyText,
                createdAt: r.createdAt,
                updatedAt: r.updatedAt,
                sortOrder: r.sortOrder
            )
            apply = { entry in
                // Resurrection: delete any local tombstone for this id
                let tDesc = FetchDescriptor<Tombstone>(predicate: #Predicate { $0.id == entryId })
                if let t = try? context.fetch(tDesc).first {
                    context.delete(t)
                }

                entry.folder = r.folderId.flatMap { fid in
                    let fDesc = FetchDescriptor<Folder>(predicate: #Predicate { $0.id == fid })
                    return try? context.fetch(fDesc).first
                }
                entry.version = r.version
                entry.observedVersion = max(r.observedVersion, r.version)
                entry.audioHash = r.audioHash
                entry.importedAudio = r.importedAudio
                entry.bodyHash = r.bodyHash ?? FileHashing.sha256(string: pending.bodyText)
                entry.fileSize = r.fileSize
                entry.finishedAt = r.finishedAt
                entry.finishedUpdatedAt = r.finishedUpdatedAt
                applyContentFields(r, to: entry)
                if entry.contentKind == .markdown { entry.recordBodyIdentity() }
                // An offset made in another text means nothing here.
                var peerPosition = position(of: r)
                if !peerPosition.fits(entry.textIdentity) { peerPosition.clearText() }
                entry.position = peerPosition
                entry.setTimings(
                    pending.tokensData, projectionVersion: r.tokensProjectionVersion, textHash: r.tokensTextHash,
                    audioHash: r.tokensAudioHash)
                context.insert(entry)
                applyDeferredNotes(pending.notes, context: context)
                NoteAnchoring.reanchorNotes(of: entry, in: context)
            }
        } else {
            guard let existingEntry else { return }
            entry = existingEntry
            apply = { entry in
                // Resolve folder map fresh
                let folders = (try? context.fetch(FetchDescriptor<Folder>())) ?? []
                let folderMap = Dictionary(uniqueKeysWithValues: folders.map { ($0.id, $0) })
                // First, while the entry still describes the audio being removed.
                if pending.removesAudio {
                    syncLog(
                        .audioDropped,
                        "SyncEngine: Entry \(entryId): peer's text edit dropped its audio — removing ours")
                    AudioLibrary.removeAudio(from: entry)
                }
                applyEntryMetadata(r, to: entry, localFolderMap: folderMap)

                if pending.needsBody {
                    entry.replaceBody(pending.bodyText)
                    entry.bodyHash = r.bodyHash ?? FileHashing.sha256(string: pending.bodyText)
                }
                if pending.needsTokens {
                    entry.setTimings(
                        pending.tokensData, projectionVersion: r.tokensProjectionVersion,
                        textHash: r.tokensTextHash, audioHash: r.tokensAudioHash)
                }
                // Peer notes point into the new body; notes created only here still point into the old one.
                applyDeferredNotes(pending.notes, context: context)
                NoteAnchoring.reanchorNotes(of: entry, in: context)
                if pending.needsAudio, let hash = staged?.hash {
                    entry.position.dropSecondsThatCannotFollow(to: hash)
                }
                // Again: the peer's text position applies only now that its text is here.
                mergePosition(remote: r, local: entry)
            }
        }

        let previousTokens = entry.tokens
        if let staged {
            do {
                try AudioLibrary.install(
                    staged.file, as: staged.destination, in: entry,
                    tokens: pending.isInsert || pending.needsTokens ? pending.tokensData : entry.tokens,
                    hash: staged.hash, update: apply)
            } catch {
                syncLog(.error, "SyncEngine: Failed to install audio for \(entryId): \(error)")
                syncLog(.warning, "SyncEngine: Entry \(entryId) skipped — will retry on next sync")
                discardPending(entryId: entryId)
                checkCompletion(for: fromPeerUUID, manager: manager)
                return
            }
        } else {
            apply(entry)
            // Installing audio does this itself; here timings or a position arrived without it.
            if pending.isInsert {
                entry.keepPlaceAsText()
            } else {
                entry.keepPlaceAsText(previousTimings: previousTokens)
            }
        }

        try? context.save()
        // The chapter is applied, so the place that waited for it can be judged against its text identity.
        if let folder = entry.folder, let place = pendingReadingPlaces[folder.id], place.entryID == entryId {
            pendingReadingPlaces.removeValue(forKey: folder.id)
            if folder.mergeReadingPlace(place) { try? context.save() }
        }
        discardPending(entryId: entryId)
        checkCompletion(for: fromPeerUUID, manager: manager)
    }

    private static func applyCover(
        folderId: UUID, tempURL: URL, context: ModelContext, fromPeerUUID: UUID, manager: P2PManager
    ) {
        let fm = FileManager.default
        let docs = fm.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let coversDir = docs.appendingPathComponent("Covers")
        try? fm.createDirectory(at: coversDir, withIntermediateDirectories: true)

        let desc = FetchDescriptor<Folder>(predicate: #Predicate { $0.id == folderId })
        guard let folder = try? context.fetch(desc).first else {
            try? fm.removeItem(at: tempURL)
            pendingFolderCovers.removeValue(forKey: folderId)
            checkCompletion(for: fromPeerUUID, manager: manager)
            return
        }

        let fileName = folder.coverImageName ?? "\(UUID().uuidString).jpg"
        let destURL = coversDir.appendingPathComponent(fileName)
        try? fm.removeItem(at: destURL)
        try? fm.moveItem(at: tempURL, to: destURL)
        folder.coverImageName = fileName
        folder.coverHash = (try? FileHashing.sha256(url: destURL))
        try? context.save()

        pendingFolderCovers.removeValue(forKey: folderId)
        checkCompletion(for: fromPeerUUID, manager: manager)
    }

    // MARK: - Helpers

    private static func hashesDisagree(localHash: String?, remoteHash: String?) -> Bool {
        return localHash != remoteHash
    }
}
