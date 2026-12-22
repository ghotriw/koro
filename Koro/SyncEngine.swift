import BookImport
import Foundation
import SwiftData

/// Implements the diff/merge algorithm from P2P_SYNC_ARCHITECTURE.md §4.
@MainActor
enum SyncEngine {

    // MARK: - Pending resource tracking

    /// What one sync has staged and waits for. Peer sync has one for the process; every run over a sync folder has its
    /// own, since it waits for downloads while anything else may run (`separately`).
    fileprivate final class Session {
        /// Staged incoming entries — DB is NOT mutated until `isComplete`.
        var entries: [UUID: PendingEntry] = [:]
        /// Covers awaited, by folder.
        var covers: [UUID: PendingCover] = [:]
        /// A book's reading place whose chapter is staged by this sync, by the folder's id: it is merged once the entry
        /// is applied, with the text identity the entry then has.
        var readingPlaces: [UUID: BookReadingPlace] = [:]
        /// Books arriving whole, by the folder's id: nothing of one is in the library until all of it has been received
        /// and verified.
        var books: [UUID: PendingBook] = [:]
        /// Where books' files live.
        var bookStorage = BookStorage()
        /// Outgoing file transfers per peer.
        var inFlightSends: [UUID: Int] = [:]
        /// Total work units (outgoing + incoming resources) and completed units per peer.
        var totalWork: [UUID: Int] = [:]
        var completedWork: [UUID: Int] = [:]
        /// The first failure to write into the library, until `throwFailure` takes it.
        var failure: (any Error)?
    }

    @TaskLocal fileprivate static var session = Session()

    /// Runs `operation` with pending state of its own, and drops what is left of it at the end.
    static func separately<T>(books: BookStorage, _ operation: () async throws -> T) async rethrows -> T {
        let own = Session()
        own.bookStorage = books
        return try await $session.withValue(own) {
            defer { discardAll() }
            return try await operation()
        }
    }

    private static var pendingEntryResources: [UUID: PendingEntry] {
        get { session.entries }
        set { session.entries = newValue }
    }
    private static var pendingFolderCovers: [UUID: PendingCover] {
        get { session.covers }
        set { session.covers = newValue }
    }
    private static var pendingReadingPlaces: [UUID: BookReadingPlace] {
        get { session.readingPlaces }
        set { session.readingPlaces = newValue }
    }
    private static var pendingBooks: [UUID: PendingBook] {
        get { session.books }
        set { session.books = newValue }
    }
    private static var inFlightSends: [UUID: Int] {
        get { session.inFlightSends }
        set { session.inFlightSends = newValue }
    }
    private static var totalWork: [UUID: Int] {
        get { session.totalWork }
        set { session.totalWork = newValue }
    }
    private static var completedWork: [UUID: Int] {
        get { session.completedWork }
        set { session.completedWork = newValue }
    }
    /// Tests point it at a temporary directory.
    static var bookStorage: BookStorage {
        get { session.bookStorage }
        set { session.bookStorage = newValue }
    }

    fileprivate struct PendingCover {
        /// The peer whose record names the cover, and who sends it.
        let peerUUID: UUID
        let hash: String
    }

    /// Told the name of every resource this device sends, for tests.
    static var onSend: ((String) -> Void)?

    /// Called before a merge reads the library; tests make it throw.
    static var willRead: (() throws -> Void)?
    /// Called before a merge saves the library; tests make it throw.
    static var willSave: (() throws -> Void)?

    private static func updateProgress(for peerUUID: UUID, manager: P2PManager?) {
        let total = totalWork[peerUUID] ?? 0
        let completed = completedWork[peerUUID] ?? 0
        if total > 0 && completed < total {
            manager?.setPeerState(peerUUID, .transferring(completed: completed, total: total))
        }
    }

    private static func incrementSend(for peerUUID: UUID) {
        inFlightSends[peerUUID, default: 0] += 1
    }

    private static func decrementSend(for peerUUID: UUID, manager: P2PManager?) {
        inFlightSends[peerUUID, default: 0] -= 1
        completedWork[peerUUID, default: 0] += 1
        updateProgress(for: peerUUID, manager: manager)
        checkCompletion(for: peerUUID, manager: manager)
    }

    private static func checkCompletion(for peerUUID: UUID, manager: P2PManager?) {
        let receiving = pendingEntryResources.count > 0 || pendingFolderCovers.count > 0 || pendingBooks.count > 0
        let sending = (inFlightSends[peerUUID] ?? 0) > 0
        if !receiving && !sending {
            totalWork.removeValue(forKey: peerUUID)
            completedWork.removeValue(forKey: peerUUID)
            syncLog(.finished, "SyncEngine: All transfers complete for \(peerUUID). State -> .synced")
            manager?.setPeerState(peerUUID, .synced)
        }
    }

    fileprivate struct PendingEntry {
        let record: SyncManifest.EntryRecord
        /// The peer whose manifest staged it, and who sends its resources.
        let peerUUID: UUID
        let isInsert: Bool  // true → create new Entry; false → update existing
        let needsBody: Bool
        /// Cleared for an insert when the peer says it has no file to send.
        var needsAudio: Bool
        let needsTokens: Bool

        /// The peer's text edit dropped the audio: remove ours when the entry is applied.
        var removesAudio = false
        /// A chapter document of another hash than ours, or of a chapter we do not have, outside a book arriving
        /// whole.
        var needsDocument = false
        /// Only the file of audio this device already has the record of, asked for because it is missing here: the
        /// record is not applied, and the file is checked against the hash we hold.
        var audioOnly = false
        /// The entry is a chapter of this book, which is arriving whole: it is applied after the book, and only
        /// carries the chapter's audio and word timings.
        var bookID: UUID?
        var documentReceived = false
        /// The received document, verified against the record's `documentHash`, staged outside the library.
        var documentFile: URL?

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
            (!needsBody || bodyReceived) && (!needsDocument || documentReceived) && (!needsAudio || audioReceived)
                && (!needsTokens || tokensReceived)
        }
    }

    /// A book that has not arrived yet. Staged files stay outside the library until the whole book is complete.
    fileprivate struct PendingBook {
        let record: SyncManifest.FolderRecord
        let peerUUID: UUID
        /// The book's chapters as the peer's manifest lists them.
        let chapters: [SyncManifest.EntryRecord]
        /// Chapters that still wait for audio or word timings: they come in with an older version, so the next
        /// sync asks for what did not arrive.
        let chaptersWithMedia: Set<UUID>
        var notes: [SyncManifest.NoteRecord] = []
        var payload: BookDataPayload?
        /// Staged documents and resources, each verified, by chapter and by hash.
        var documents: [UUID: URL] = [:]
        var resources: [String: URL] = [:]
        var coverFile: URL?

        var requiredResources: Set<String> { Set(payload?.resources.map(\.hash) ?? []) }

        var isComplete: Bool {
            payload != nil && documents.count == chapters.count && Set(resources.keys) == requiredResources
        }

        /// Everything staged, to be removed when the book is applied or dropped.
        var stagedFiles: [URL] {
            Array(documents.values) + Array(resources.values) + [coverFile].compactMap { $0 }
        }
    }

    // MARK: - Main merge entry point

    static func merge(
        remote: SyncManifest,
        remotePeerUUID: UUID,
        context: ModelContext,
        manager: P2PManager?
    ) {
        syncLog(.merge, "SyncEngine: Starting merge with peer \(remotePeerUUID)")
        do {
            try mergeManifest(remote, remotePeerUUID: remotePeerUUID, context: context, manager: manager)
        } catch {
            syncLog(.error, "SyncEngine: The merge with \(remotePeerUUID) stopped: \(error)")
            // Only this peer's: another can be in the middle of its transfer.
            discard(from: remotePeerUUID)
            manager?.setPeerState(remotePeerUUID, .failed(error.localizedDescription))
        }
    }

    // MARK: - From a folder

    /// Merges the manifest another device published in the sync folder. Nothing is sent. What the merge waits for is
    /// in `needs(from:)`; each is answered with `handleReceivedResource`, or `resourceUnavailable` to go on without it.
    static func merge(published remote: SyncManifest, by deviceID: UUID, context: ModelContext) throws {
        do {
            session.failure = nil
            try mergeManifest(remote, remotePeerUUID: deviceID, context: context, manager: nil)
            try throwFailure()
        } catch {
            discard(from: deviceID)
            throw error
        }
    }

    /// Throws the first failure to write into the library since the last call, if any. A resource is applied as soon as
    /// the last one its record waits for arrives, so `handleReceivedResource` cannot say it was not saved.
    static func throwFailure() throws {
        defer { session.failure = nil }
        if let failure = session.failure { throw failure }
    }

    /// Keeps `error` for `throwFailure`, unless it is about what arrived: that holds back its own record only.
    private static func noteFailure(_ error: any Error) {
        if error is BookSyncError || error is DecodingError || error is AudioLibrary.UnusableTimings { return }
        if session.failure == nil { session.failure = error }
    }

    private static func save(_ context: ModelContext) throws {
        try willSave?()
        try context.save()
    }

    /// For changes already made in the context: a failure is logged and kept for `throwFailure`.
    private static func saveOrNote(_ context: ModelContext) {
        do {
            try save(context)
        } catch {
            syncLog(.error, "SyncEngine: The library could not be saved: \(error)")
            noteFailure(error)
        }
    }

    struct Need: Hashable {
        /// As in `handleReceivedResource`.
        let name: String
        /// The object that is the resource.
        let hash: String
        /// False for audio that was not in the folder when its record was published: nobody may ever put it there.
        var isShared = true

        var isAudio: Bool { name.hasPrefix("audio:") }
    }

    /// What the merge of the device's manifest still waits for: texts and books first, audio last.
    static func needs(from deviceID: UUID) -> [Need] {
        var needs: [Need] = []
        var audio: [Need] = []
        func add(_ name: String, _ hash: String?) {
            if let hash { needs.append(Need(name: name, hash: hash)) }
        }
        for (id, book) in pendingBooks where book.peerUUID == deviceID {
            if book.payload == nil { add("bookdata:\(id.uuidString)", book.record.bookDataHash) }
            for chapter in book.chapters where book.documents[chapter.id] == nil {
                add("doc:\(chapter.id.uuidString)", chapter.documentHash)
            }
            for hash in book.requiredResources where book.resources[hash] == nil {
                add("bookres:\(id.uuidString):\(hash)", hash)
            }
        }
        for (id, entry) in pendingEntryResources where entry.peerUUID == deviceID {
            if entry.needsBody, !entry.bodyReceived { add("body:\(id.uuidString)", entry.record.bodyHash) }
            if entry.needsDocument, !entry.documentReceived { add("doc:\(id.uuidString)", entry.record.documentHash) }
            if entry.needsTokens, !entry.tokensReceived { add("tokens:\(id.uuidString)", entry.record.tokensHash) }
            if entry.needsAudio, !entry.audioReceived, let hash = entry.record.audioHash {
                audio.append(
                    Need(name: "audio:\(id.uuidString)", hash: hash, isShared: entry.record.audioIsShared))
            }
        }
        for (id, cover) in pendingFolderCovers where cover.peerUUID == deviceID && pendingBooks[id]?.coverFile == nil {
            add("cover:\(id.uuidString)", cover.hash)
        }
        return needs.sorted { $0.name < $1.name } + audio.sorted { $0.name < $1.name }
    }

    /// Waits for the files of audio that is missing here and that the manifest names too.
    static func awaitMissingAudio(in remote: SyncManifest, from deviceID: UUID, context: ModelContext) throws {
        let entries = Dictionary(
            try context.fetch(FetchDescriptor<Entry>()).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for record in remote.entries {
            if let entry = entries[record.id] { requestMissingAudio(record, for: entry, peerUUID: deviceID) }
        }
    }

    /// Drops what the merge of the device's manifest still waits for. The next merge asks for it again.
    static func discard(from deviceID: UUID) {
        peerDisconnected(deviceID)
        for (id, entry) in pendingEntryResources where entry.peerUUID == deviceID { discardPending(entryId: id) }
        for (id, cover) in pendingFolderCovers where cover.peerUUID == deviceID {
            pendingFolderCovers.removeValue(forKey: id)
        }
        totalWork.removeValue(forKey: deviceID)
        completedWork.removeValue(forKey: deviceID)
    }

    /// - Throws: when the library cannot be read, before anything changes, or cannot be saved. A library that cannot be
    ///   read must never be taken for an empty one.
    private static func mergeManifest(
        _ remote: SyncManifest, remotePeerUUID: UUID, context: ModelContext, manager: P2PManager?
    ) throws {
        try willRead?()
        _ = try context.fetch(FetchDescriptor<Note>())
        _ = try context.fetch(FetchDescriptor<Entry>())
        _ = try context.fetch(FetchDescriptor<Tombstone>())
        // A book the peer deleted goes first, with nothing else pending in the context (see `DeletionService`).
        let keptBooks = try deleteBooksDeleted(by: remote, context: context)
        let localFolders = try context.fetch(FetchDescriptor<Folder>())
        let localEntries = try context.fetch(FetchDescriptor<Entry>())
        let localTombstones = try context.fetch(FetchDescriptor<Tombstone>())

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
                local: localFolderMap[id], remote: remoteFolderMap[id], remoteManifest: remote,
                localTomb: localTombstoneMap[id], remoteTomb: remoteTombstoneMap[id],
                context: context,
                localFolderMap: &localFolderMap,
                peerCoverHashes: peerCoverHashes,
                localCoverByHash: localCoverByHash,
                remotePeerUUID: remotePeerUUID, manager: manager
            )
        }

        // The chapters of the books that arrive whole, by chapter.
        var bookOfChapter: [UUID: UUID] = [:]
        for (bookID, book) in pendingBooks {
            for chapter in book.chapters { bookOfChapter[chapter.id] = bookID }
        }

        for id in allEntryIDs where bookOfChapter[id] == nil {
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
        let localNotes = try context.fetch(FetchDescriptor<Note>()).filter { !$0.isDeleted }
        let localNoteMap = Dictionary(uniqueKeysWithValues: localNotes.map { ($0.id, $0) })
        let remoteNoteMap = Dictionary(uniqueKeysWithValues: (remote.notes ?? []).map { ($0.id, $0) })
        let allNoteIDs = Set(localNoteMap.keys)
            .union(remoteNoteMap.keys)
            .union(localTombstoneMap.filter { $0.value.entityType == "note" }.keys)
            .union(remoteTombstoneMap.filter { $0.value.entityType == "note" }.keys)

        var entriesWithAppliedNotes: Set<UUID> = []
        for id in allNoteIDs {
            // A chapter of a book arriving whole: its notes come in with the book.
            if let r = remoteNoteMap[id], let bookID = bookOfChapter[r.entryId] {
                pendingBooks[bookID]?.notes.append(r)
                continue
            }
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
        let liveIDs = Set(
            try context.fetch(FetchDescriptor<Note>()).filter { !$0.isDeleted }.map(\.id)
                + context.fetch(FetchDescriptor<Entry>()).filter { !$0.isDeleted }.map(\.id)
                + context.fetch(FetchDescriptor<Folder>()).filter { !$0.isDeleted }.map(\.id))

        // Tombstone sync. Read again: deleting a folder above can have written some, and what came back dropped its own.
        let tombstones = Dictionary(
            try context.fetch(FetchDescriptor<Tombstone>()).filter { !$0.isDeleted }.map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first })
        for rt in remote.tombstones {
            if let lt = tombstones[rt.id] {
                if rt.version > lt.version {
                    syncLog(
                        .tombstone,
                        "SyncEngine: Updating tombstone \(rt.entityType) \(rt.id) (v\(lt.version) → v\(rt.version))")
                    lt.version = rt.version
                    lt.deletedAt = rt.deletedAt
                }
            } else if liveIDs.contains(rt.id) {
                // The record outranked this tombstone (kept or resurrected above) — don't hold both.
                syncLog(.skipped, "SyncEngine: Not importing tombstone for live \(rt.entityType) \(rt.id)")
            } else if keptBooks.contains(rt.id) || pendingBooks[rt.id] != nil || bookOfChapter[rt.id] != nil {
                syncLog(.skipped, "SyncEngine: Not importing tombstone \(rt.id) of a book kept or arriving")
            } else if pendingEntryResources[rt.id] == nil {
                // Don't import a tombstone for an id we're currently staging as a resurrection
                syncLog(.tombstone, "SyncEngine: Importing tombstone \(rt.entityType) \(rt.id) v\(rt.version)")
                let t = Tombstone(id: rt.id, entityType: rt.entityType, deletedAt: rt.deletedAt, version: rt.version)
                context.insert(t)
            }
        }

        try save(context)
        let pendingEntries = pendingEntryResources.count
        let pendingCovers = pendingFolderCovers.count
        let outgoing = inFlightSends[remotePeerUUID] ?? 0

        var incomingCount = pendingCovers
        // A book's data and its documents; its resources are counted once the data is here.
        for book in pendingBooks.values { incomingCount += 1 + book.chapters.count }
        for p in pendingEntryResources.values {
            if p.needsBody { incomingCount += 1 }
            if p.needsDocument { incomingCount += 1 }
            if p.needsAudio { incomingCount += 1 }
            if p.needsTokens { incomingCount += 1 }
        }

        let total = outgoing + incomingCount
        totalWork[remotePeerUUID] = total
        completedWork[remotePeerUUID] = 0
        if total > 0 {
            manager?.setPeerState(remotePeerUUID, .transferring(completed: 0, total: total))
        }

        syncLog(
            .summary,
            "SyncEngine: Merge done. pendingEntries=\(pendingEntries) pendingCovers=\(pendingCovers) outgoingSends=\(outgoing) totalItems=\(total)"
        )
        checkCompletion(for: remotePeerUUID, manager: manager)
    }

    // MARK: - Books

    /// Deletes the books the peer deleted, before anything else in the merge changes the context: a failed save
    /// of a deletion rolls the context back, which must not take other changes with it. Returns the ids of the
    /// books that stay (a failed deletion) and of their chapters, so nothing else of the merge touches them.
    private static func deleteBooksDeleted(by remote: SyncManifest, context: ModelContext) throws -> Set<UUID> {
        let tombstones = Dictionary(
            remote.tombstones.filter { $0.entityType == "folder" }.map { ($0.id, $0) }, uniquingKeysWith: { $1 })
        let remoteFolders = Set(remote.folders.map(\.id))
        var kept: Set<UUID> = []
        for folder in try context.fetch(FetchDescriptor<Folder>()) where folder.hasImportedBook {
            guard let tombstone = tombstones[folder.id], !remoteFolders.contains(folder.id),
                tombstone.version >= folder.version
            else { continue }
            let chapters = folder.entries.map(\.id)
            syncLog(.deleted, "Book \(folder.id) [\(folder.name)]: deleted on the peer → delete with its files")
            do {
                try DeletionService.delete(folder, in: context, books: bookStorage, tombstones: false)
            } catch {
                syncLog(.error, "SyncEngine: could not delete book \(folder.id): \(error) — kept")
                noteFailure(error)
                kept.insert(folder.id)
                kept.formUnion(chapters)
            }
        }
        return kept
    }

    /// Registers a book that is not here. Its chapters and their documents are the peer's; nothing enters the
    /// library until `applyBook`.
    private static func stageBook(
        _ r: SyncManifest.FolderRecord, in remote: SyncManifest, localCoverByHash: [String: String], peerUUID: UUID,
        waitsForAudio: Bool
    ) {
        let chapters = remote.entries.filter { $0.folderId == r.id }.sorted { $0.sortOrder < $1.sortOrder }
        // A book is made of chapter documents. Anything else is not a book this device can hold whole.
        guard chapters.allSatisfy({ $0.contentKind == .document && $0.documentHash != nil }) else {
            syncLog(.rejected, "Book \(r.id) [\(r.name)]: a chapter without a document — not taken")
            return
        }
        discardPendingBook(r.id)
        var withMedia: Set<UUID> = []
        for chapter in chapters {
            let hasAudio = chapter.audioHash != nil
            let needsTokens = chapter.tokensHash.map { $0 != FileHashing.emptyHash } ?? hasAudio
            guard hasAudio || needsTokens else { continue }
            let needsAudio = hasAudio && waitsForAudio
            withMedia.insert(chapter.id)
            setPending(
                PendingEntry(
                    record: chapter, peerUUID: peerUUID, isInsert: false, needsBody: false, needsAudio: needsAudio,
                    needsTokens: needsTokens, bookID: r.id))
        }
        pendingBooks[r.id] = PendingBook(
            record: r, peerUUID: peerUUID, chapters: chapters, chaptersWithMedia: withMedia)
        if let hash = r.coverHash, localCoverByHash[hash] == nil {
            pendingFolderCovers[r.id] = PendingCover(peerUUID: peerUUID, hash: hash)
        }
        syncLog(.folder, "Book \(r.id) [\(r.name)]: staged with \(chapters.count) chapters")
    }

    private static func discardPendingBook(_ id: UUID) {
        guard let book = pendingBooks.removeValue(forKey: id) else { return }
        for url in book.stagedFiles { try? FileManager.default.removeItem(at: url) }
        for chapter in book.chapters where pendingEntryResources[chapter.id]?.bookID == id {
            discardPending(entryId: chapter.id)
        }
        pendingFolderCovers.removeValue(forKey: id)
    }

    /// Drops everything staged or counted by any sync, with the files received for it. For erasing the library:
    /// nothing of an earlier sync is applied afterwards.
    static func discardAll() {
        for id in Array(pendingBooks.keys) { discardPendingBook(id) }
        for id in Array(pendingEntryResources.keys) { discardPending(entryId: id) }
        pendingFolderCovers.removeAll()
        pendingReadingPlaces.removeAll()
        inFlightSends.removeAll()
        totalWork.removeAll()
        completedWork.removeAll()
    }

    /// The connection to the peer ended: what it was sending of a book is dropped, nothing of it was applied.
    static func peerDisconnected(_ peerUUID: UUID) {
        for (id, book) in pendingBooks where book.peerUUID == peerUUID {
            syncLog(.warning, "SyncEngine: book \(id) was not complete when \(peerUUID) disconnected — dropped")
            discardPendingBook(id)
        }
    }

    /// Takes a staged file of a book: the payload, a document or a resource, each checked against its hash.
    /// A file that does not match drops the whole book.
    private static func receiveBookFile(
        type: String, id: String, at tempURL: URL, from peerUUID: UUID, context: ModelContext, manager: P2PManager?
    ) {
        let fm = FileManager.default
        func reject(_ bookID: UUID, _ why: String) {
            syncLog(.rejected, "SyncEngine: book \(bookID): \(why) — the whole book is dropped")
            try? fm.removeItem(at: tempURL)
            discardPendingBook(bookID)
            checkCompletion(for: peerUUID, manager: manager)
        }
        switch type {
        case "bookdata":
            guard let bookID = UUID(uuidString: id), let book = pendingBooks[bookID], book.peerUUID == peerUUID,
                book.payload == nil, let hash = book.record.bookDataHash
            else { return discardUnrequested(tempURL, type, id) }
            defer { try? fm.removeItem(at: tempURL) }
            guard let data = try? Data(contentsOf: tempURL),
                let payload = try? BookDataPayload.decode(data, expectedHash: hash), payload.resourceHashesAreFileNames
            else { return reject(bookID, "its data does not match its hash") }
            // The contents name a chapter the peer did not list: not a whole book.
            guard payload.chapterIDs.isSubset(of: Set(book.chapters.map(\.id))) else {
                return reject(bookID, "its contents name a chapter that is missing")
            }
            pendingBooks[bookID]?.payload = payload
            totalWork[peerUUID, default: 0] += Set(payload.resources.map(\.hash)).count
            applyBookIfComplete(bookID, context: context, manager: manager, fromPeerUUID: peerUUID)

        case "bookres":
            let parts = id.split(separator: ":", maxSplits: 1).map(String.init)
            guard parts.count == 2, let bookID = UUID(uuidString: parts[0]), let book = pendingBooks[bookID],
                book.peerUUID == peerUUID, book.requiredResources.contains(parts[1]), book.resources[parts[1]] == nil
            else { return discardUnrequested(tempURL, type, id) }
            guard (try? FileHashing.sha256(url: tempURL)) == parts[1] else {
                return reject(bookID, "a resource does not match its hash")
            }
            pendingBooks[bookID]?.resources[parts[1]] = tempURL
            applyBookIfComplete(bookID, context: context, manager: manager, fromPeerUUID: peerUUID)

        default:
            try? fm.removeItem(at: tempURL)
        }
    }

    /// The peer has no file for a resource of a book or a document we wait for. Drops the book, or the entry that
    /// asked for the document. Returns whether something was waiting for it.
    private static func dropBookWaitingFor(_ type: String, _ id: String, peer: UUID) -> Bool {
        switch type {
        case "bookdata", "bookres":
            let bookID = UUID(uuidString: String(id.prefix(36)))
            guard let bookID, let book = pendingBooks[bookID], book.peerUUID == peer else { return false }
            syncLog(.warning, "SyncEngine: \(peer) has no \(type) for book \(bookID) — the book is not taken")
            discardPendingBook(bookID)
            return true
        default:
            guard let entryID = UUID(uuidString: id) else { return false }
            if let bookID = pendingBooks.first(where: { $0.value.chapters.contains { $0.id == entryID } })?.key,
                pendingBooks[bookID]?.peerUUID == peer
            {
                syncLog(.warning, "SyncEngine: \(peer) has no document for \(entryID) — book \(bookID) is not taken")
                discardPendingBook(bookID)
                return true
            }
            if let pending = pendingEntryResources[entryID], pending.peerUUID == peer, pending.needsDocument,
                !pending.documentReceived
            {
                syncLog(.warning, "SyncEngine: \(peer) has no document for \(entryID) — entry left as it is")
                discardPending(entryId: entryID)
                return true
            }
            return false
        }
    }

    private static func discardUnrequested(_ url: URL, _ type: String, _ id: String) {
        syncLog(.rejected, "Unrequested \(type) \(id) — discarded")
        try? FileManager.default.removeItem(at: url)
    }

    /// A chapter document: a chapter of a book arriving, or an entry that asked for one.
    private static func receiveDocument(
        entryId: UUID, at tempURL: URL, from peerUUID: UUID, context: ModelContext, manager: P2PManager?
    ) {
        let fm = FileManager.default
        if let bookID = pendingBooks.first(where: { $0.value.chapters.contains { $0.id == entryId } })?.key,
            let book = pendingBooks[bookID], book.peerUUID == peerUUID, book.documents[entryId] == nil,
            let chapter = book.chapters.first(where: { $0.id == entryId })
        {
            guard (try? FileHashing.sha256(url: tempURL)) == chapter.documentHash else {
                syncLog(.rejected, "SyncEngine: book \(bookID): the document of \(entryId) does not match its hash")
                try? fm.removeItem(at: tempURL)
                discardPendingBook(bookID)
                checkCompletion(for: peerUUID, manager: manager)
                return
            }
            pendingBooks[bookID]?.documents[entryId] = tempURL
            applyBookIfComplete(bookID, context: context, manager: manager, fromPeerUUID: peerUUID)
            return
        }
        guard let pending = pendingEntryResources[entryId], pending.needsDocument, pending.peerUUID == peerUUID,
            !pending.documentReceived
        else { return discardUnrequested(tempURL, "doc", entryId.uuidString) }
        guard (try? FileHashing.sha256(url: tempURL)) == pending.record.documentHash else {
            syncLog(.rejected, "SyncEngine: the document of \(entryId) does not match its hash — entry left as it is")
            try? fm.removeItem(at: tempURL)
            discardPending(entryId: entryId)
            checkCompletion(for: peerUUID, manager: manager)
            return
        }
        if let previous = pending.documentFile, previous != tempURL { try? fm.removeItem(at: previous) }
        pendingEntryResources[entryId]?.documentReceived = true
        pendingEntryResources[entryId]?.documentFile = tempURL
        flushIfComplete(entryId: entryId, context: context, manager: manager, fromPeerUUID: peerUUID)
    }

    private static func applyBookIfComplete(
        _ id: UUID, context: ModelContext, manager: P2PManager?, fromPeerUUID: UUID
    ) {
        guard let book = pendingBooks[id], book.isComplete, let payload = book.payload else {
            syncLog(.waiting, "SyncEngine: Book \(id) waiting for more resources...")
            return
        }
        syncLog(.completed, "SyncEngine: Book \(id) complete and verified, applying")
        let r = book.record

        // It appeared meanwhile (a backup restore): the next merge compares the two as usual.
        let existing = (try? context.fetch(FetchDescriptor<Folder>(predicate: #Predicate { $0.id == id }))) ?? []
        guard existing.isEmpty else {
            discardPendingBook(id)
            checkCompletion(for: fromPeerUUID, manager: manager)
            return
        }

        // One context of its own, so that a failure drops it and nothing else, and a save that succeeds is the
        // book and nothing else. The files go to staging first, as in an import.
        let work = ModelContext(context.container)
        work.autosaveEnabled = false
        let storage = bookStorage
        do {
            try storage.stage(book.resources, of: id)
            let localCovers = Dictionary(
                ((try? work.fetch(FetchDescriptor<Folder>())) ?? []).compactMap { f -> (String, String)? in
                    guard let hash = f.coverHash, let name = f.coverImageName else { return nil }
                    return (hash, name)
                }, uniquingKeysWith: { first, _ in first })
            var folders: [UUID: Folder] = [:]
            _ = insertFolder(r, context: work, localFolderMap: &folders, localCoverByHash: localCovers)
            guard let folder = folders[id] else { throw BookSyncError.invalid("folder") }
            folder.bookDataHash = r.bookDataHash
            let manifest = try Folder.manifest(of: payload)
            work.insert(manifest)
            folder.bookManifest = manifest

            let tombstoneIDs = Set(book.chapters.map(\.id) + [id])
            for tombstone in (try? work.fetch(FetchDescriptor<Tombstone>())) ?? []
            where tombstoneIDs.contains(tombstone.id) {
                work.delete(tombstone)
            }
            var inserted: [Entry] = []
            for chapter in book.chapters {
                guard let file = book.documents[chapter.id] else { throw BookSyncError.invalid("document") }
                let entry = makeChapter(
                    chapter, document: try Data(contentsOf: file),
                    sourceRefs: payload.sourceRefs[chapter.id.uuidString],
                    waitsForMedia: book.chaptersWithMedia.contains(chapter.id), in: folder)
                work.insert(entry)
                inserted.append(entry)
            }
            applyDeferredNotes(book.notes, context: work)
            NoteAnchoring.reanchorNotes(ofEntries: Set(inserted.map(\.id)), in: work)
            try save(work)
        } catch {
            syncLog(.error, "SyncEngine: Book \(id) could not be saved: \(error) — nothing of it was kept")
            noteFailure(error)
            try? FileManager.default.removeItem(at: storage.stagingDirectory(of: id))
            discardPendingBook(id)
            checkCompletion(for: fromPeerUUID, manager: manager)
            return
        }
        storage.finish(id)

        // The book is in. Its place needs the chapters, and the cover may have arrived first.
        if let folder = (try? context.fetch(FetchDescriptor<Folder>(predicate: #Predicate { $0.id == id })))?.first {
            folder.mergeReadingPlace(r.readingPlace)
            saveOrNote(context)
        }
        let coverFile = book.coverFile
        let chapters = book.chapters.map(\.id)
        pendingBooks.removeValue(forKey: id)
        for url in book.stagedFiles where url != coverFile { try? FileManager.default.removeItem(at: url) }
        if let coverFile {
            applyCover(folderId: id, tempURL: coverFile, context: context, fromPeerUUID: fromPeerUUID, manager: manager)
        }
        // Chapters whose audio or timings arrived before the book can be applied now.
        for chapterID in chapters where pendingEntryResources[chapterID]?.bookID == id {
            flushIfComplete(entryId: chapterID, context: context, manager: manager, fromPeerUUID: fromPeerUUID)
        }
        checkCompletion(for: fromPeerUUID, manager: manager)
    }

    /// A chapter of a book that arrives: its document and everything the peer's record says about it except the
    /// audio and the word timings, which are applied as an update once they have arrived.
    private static func makeChapter(
        _ r: SyncManifest.EntryRecord, document: Data, sourceRefs: Data?, waitsForMedia: Bool, in folder: Folder
    ) -> Entry {
        let entry = Entry(
            id: r.id, title: r.title, body: "", createdAt: r.createdAt,
            updatedAt: waitsForMedia ? .distantPast : r.updatedAt,
            sortOrder: r.sortOrder)
        entry.folder = folder
        // A chapter that still waits for its audio has a version below the peer's, so the next sync asks again
        // for what did not arrive.
        entry.version = waitsForMedia ? 0 : r.version
        entry.observedVersion = max(r.observedVersion, r.version)
        if !waitsForMedia {
            entry.audioHash = r.audioHash
            entry.audioOrigin = r.audioOrigin
            entry.fileSize = r.fileSize
        }
        entry.mergeAudioSource(r.audioSource, updatedAt: r.audioSourceUpdatedAt)
        entry.bodyHash = r.bodyHash
        entry.finishedAt = r.finishedAt
        entry.finishedUpdatedAt = r.finishedUpdatedAt
        applyContentFields(r, to: entry)
        entry.sourceRefs = sourceRefs
        var peerPosition = position(of: r)
        if !peerPosition.fits(entry.textIdentity) { peerPosition.clearText() }
        entry.position = peerPosition
        entry.content = EntryContent(document: document)
        return entry
    }

    /// Sends a book the peer does not have: its data and its resources. The chapters' documents go with the
    /// chapters (`pushEntry`); the source file never goes.
    private static func pushBook(_ folder: Folder, peerUUID: UUID, manager: P2PManager?) {
        guard let manager else { return }
        guard folder.hasImportedBook, let hash = folder.bookDataHash else { return }
        let id = folder.id.uuidString
        guard let payload = try? folder.bookDataPayload(), let data = try? payload.encoded(),
            FileHashing.sha256(data: data) == hash
        else {
            // A peer would refuse data its hash does not name.
            syncLog(.error, "pushBook \(folder.id) [\(folder.name)]: the book's data does not match its hash")
            sendUnavailable("bookdata:\(id)", peerUUID: peerUUID, manager: manager)
            return
        }
        send(data, named: "bookdata:\(id)", to: peerUUID, manager: manager)
        var sent: Set<String> = []
        for resource in payload.resources where sent.insert(resource.hash).inserted {
            let name = "bookres:\(id):\(resource.hash)"
            if let url = bookStorage.file(named: resource.hash, of: folder.id) {
                incrementSend(for: peerUUID)
                syncLog(.sent, "SyncEngine: Sending book resource \(name)")
                onSend?(name)
                manager.sendResource(at: url, withName: name, to: peerUUID) { err in
                    Task { @MainActor in
                        if let err = err { syncLog(.error, "SyncEngine: Send book resource error: \(err)") }
                        decrementSend(for: peerUUID, manager: manager)
                    }
                }
            } else {
                sendUnavailable("bookres:\(id):\(resource.hash)", peerUUID: peerUUID, manager: manager)
            }
        }
    }

    private static func send(_ data: Data, named name: String, to peerUUID: UUID, manager: P2PManager?) {
        guard let manager else { return }
        incrementSend(for: peerUUID)
        syncLog(.sent, "SyncEngine: Sending resource \(name)")
        onSend?(name)
        manager.sendResource(data: data, withName: name, to: peerUUID) { err in
            Task { @MainActor in
                if let err = err { syncLog(.error, "SyncEngine: Send \(name) error: \(err)") }
                decrementSend(for: peerUUID, manager: manager)
            }
        }
    }

    // MARK: - Which record wins

    private enum Winner { case remote, local, neither }

    /// The same answer on every device, whichever merges first: the higher version, then the later date, then the
    /// greater contents. A tombstone of the same version or a higher one wins over any live record.
    private static func winner(
        remote: (version: Int64, updatedAt: Date), local: (version: Int64, updatedAt: Date),
        contents: () -> (remote: [String], local: [String])
    ) -> Winner {
        if remote.version != local.version { return remote.version > local.version ? .remote : .local }
        if remote.updatedAt != local.updatedAt { return remote.updatedAt > local.updatedAt ? .remote : .local }
        let (theirs, ours) = contents()
        if theirs == ours { return .neither }
        return ours.lexicographicallyPrecedes(theirs) ? .remote : .local
    }

    // Only what the user sets and a merge takes whole is compared. What a device may keep or still wait for at the same
    // version (a cover, audio, a chapter's document, a re-anchored range) would make one side win at every sync.

    private static func winner(_ r: SyncManifest.FolderRecord, _ l: Folder) -> Winner {
        winner(remote: (r.version, r.updatedAt), local: (l.version, l.updatedAt)) {
            (
                [r.name, r.iconName, "\(r.sortOrder)", r.kind.rawValue, r.language ?? "", r.folderDescription ?? ""],
                [l.name, l.iconName, "\(l.sortOrder)", l.kind.rawValue, l.language ?? "", l.folderDescription ?? ""]
            )
        }
    }

    private static func winner(_ r: SyncManifest.EntryRecord, _ l: Entry) -> Winner {
        winner(remote: (r.version, r.updatedAt), local: (l.version, l.updatedAt)) {
            (
                [r.title, "\(r.sortOrder)", r.folderId?.uuidString ?? "", r.bodyHash ?? ""],
                [l.title, "\(l.sortOrder)", l.folder?.id.uuidString ?? "", l.bodyHash ?? ""]
            )
        }
    }

    private static func winner(_ r: SyncManifest.NoteRecord, _ l: Note) -> Winner {
        winner(remote: (r.version, r.updatedAt), local: (l.version, l.updatedAt)) {
            ([r.entryId.uuidString, r.quote, r.comment], [l.entryId.uuidString, l.quote, l.comment])
        }
    }

    // MARK: - Folder diff

    private static func processFolderDiff(
        id: UUID, local: Folder?, remote: SyncManifest.FolderRecord?, remoteManifest: SyncManifest,
        localTomb: Tombstone?, remoteTomb: SyncManifest.TombstoneRecord?,
        context: ModelContext,
        localFolderMap: inout [UUID: Folder],
        peerCoverHashes: Set<String>,
        localCoverByHash: [String: String],
        remotePeerUUID: UUID, manager: P2PManager?
    ) {
        switch (local, remote, localTomb, remoteTomb) {

        case (let l?, let r?, _, _):
            if winner(r, l) == .remote {
                syncLog(
                    .folder, "Folder \(id) [\(l.name)]: remote newer (v\(r.version) vs local v\(l.version)) → update")
                applyFolderRecord(r, to: l, localCoverByHash: localCoverByHash)
            } else if winner(r, l) == .local {
                syncLog(.folder, "Folder \(id) [\(l.name)]: local newer (v\(l.version) vs remote v\(r.version)) → push")
                pushFolder(
                    l, remote: r, peerCoverHashes: peerCoverHashes,
                    peerUUID: remotePeerUUID, manager: manager)
            } else {
                syncLog(.folder, "Folder \(id) [\(l.name)]: in sync (v\(l.version))")
            }
            // Asked for whenever a record names it: this sync brought it, or an earlier one ended without the file.
            awaitCover(of: l, from: remotePeerUUID, recordHash: r.coverHash)
            l.mergeContinuousPlayback(r.continuousPlayback, updatedAt: r.continuousPlaybackUpdatedAt)
            l.mergeLastEntry(r.lastEntryID, updatedAt: r.lastEntryUpdatedAt)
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
                if !l.hasImportedBook { deleteFolder(l, deletedBy: remoteManifest, context: context) }
            } else {
                syncLog(
                    .folder,
                    "Folder \(id) [\(l.name)]: local v\(l.version) > remote tombstone v\(rt.version) → push (resurrect)"
                )
                pushFolder(
                    l, remote: nil, peerCoverHashes: peerCoverHashes,
                    peerUUID: remotePeerUUID, manager: manager)
            }

        case (nil, let r?, let lt?, _):
            if r.version > lt.version {
                syncLog(
                    .folder,
                    "Folder \(id) [\(r.name)]: remote v\(r.version) > local tombstone v\(lt.version) → insert (resurrect)"
                )
                if r.bookDataHash != nil {
                    stageBook(
                        r, in: remoteManifest, localCoverByHash: localCoverByHash, peerUUID: remotePeerUUID,
                        waitsForAudio: manager != nil)
                    return
                }
                context.delete(lt)
                let folder = insertFolder(
                    r, context: context, localFolderMap: &localFolderMap, localCoverByHash: localCoverByHash)
                awaitCover(of: folder, from: remotePeerUUID, recordHash: r.coverHash)
            } else {
                syncLog(
                    .skipped,
                    "Folder \(id) [\(r.name)]: SKIPPED — local tombstone v\(lt.version) ≥ remote v\(r.version)")
            }

        case (nil, let r?, nil, _):
            syncLog(.folder, "Folder \(id) [\(r.name)]: new remote → insert")
            if r.bookDataHash != nil {
                stageBook(
                    r, in: remoteManifest, localCoverByHash: localCoverByHash, peerUUID: remotePeerUUID,
                    waitsForAudio: manager != nil)
                return
            }
            let folder = insertFolder(
                r, context: context, localFolderMap: &localFolderMap, localCoverByHash: localCoverByHash)
            awaitCover(of: folder, from: remotePeerUUID, recordHash: r.coverHash)

        case (let l?, nil, _, nil):
            syncLog(.folder, "Folder \(id) [\(l.name)]: missing on remote, no tombstone → push")
            pushFolder(
                l, remote: nil, peerCoverHashes: peerCoverHashes,
                peerUUID: remotePeerUUID, manager: manager)

        case (nil, nil, _, _):
            break
        }
    }

    /// Deletes an ordinary folder with everything in it. An entry the other device did not know, or knew in an older
    /// version, goes with the folder too: it gets a tombstone of its own version, which the others then take.
    private static func deleteFolder(_ folder: Folder, deletedBy remote: SyncManifest, context: ModelContext) {
        let deleted = Dictionary(remote.tombstones.map { ($0.id, $0.version) }, uniquingKeysWith: max)
        for entry in folder.entries where deleted[entry.id].map({ $0 < entry.version }) ?? true {
            context.insert(Tombstone(id: entry.id, entityType: "entry", version: entry.version))
        }
        try? DeletionService.delete(folder, in: context, tombstones: false)
    }

    private static func applyFolderRecord(
        _ r: SyncManifest.FolderRecord, to l: Folder, localCoverByHash: [String: String]
    ) {
        l.name = r.name
        l.iconName = r.iconName
        l.sortOrder = r.sortOrder
        applyBookMetadata(r, to: l)
        l.version = r.version
        l.observedVersion = max(r.observedVersion, r.version)
        l.updatedAt = r.updatedAt

        l.awaitedCoverHash = nil
        if let peerHash = r.coverHash {
            if l.coverHash != peerHash {
                if let copy = localCoverByHash[peerHash].flatMap(copyOfCover) {
                    // Dedup: reuse a local file with matching hash. Plan §4 step 3.
                    if let oldName = l.coverImageName { CoverImageManager.shared.deleteImage(named: oldName) }
                    l.coverImageName = copy
                    l.coverHash = peerHash
                } else {
                    // The cover here stays until the new one arrives.
                    l.awaitedCoverHash = peerHash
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
    }

    private static func awaitCover(of folder: Folder, from peerUUID: UUID, recordHash: String?) {
        guard let hash = folder.awaitedCoverHash, hash == recordHash else { return }
        pendingFolderCovers[folder.id] = PendingCover(peerUUID: peerUUID, hash: hash)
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
        applyBookMetadata(r, to: f)
        f.lastEntryID = r.lastEntryID
        f.lastEntryUpdatedAt = r.lastEntryUpdatedAt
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
    private static func copyOfCover(_ name: String) -> String? {
        guard let source = CoverImageManager.shared.getURL(for: name) else { return nil }
        let copy = "\(UUID().uuidString).jpg"
        let destination = source.deletingLastPathComponent().appendingPathComponent(copy)
        return (try? FileManager.default.copyItem(at: source, to: destination)).map { copy }
    }

    // MARK: - Entry diff

    private static func processEntryDiff(
        id: UUID, local: Entry?, remote: SyncManifest.EntryRecord?,
        localTomb: Tombstone?, remoteTomb: SyncManifest.TombstoneRecord?,
        context: ModelContext,
        localFolderMap: [UUID: Folder],
        remotePeerUUID: UUID, manager: P2PManager?
    ) {
        // A chapter is never deleted, or inserted, apart from its book.
        if let l = local, l.isInImportedBook, remote == nil, remoteTomb != nil {
            syncLog(.skipped, "Entry \(id) [\(l.title)]: a chapter of a book follows its book — not deleted alone")
            return
        }
        if local == nil, let r = remote, r.contentKind == .document,
            r.folderId.map({ localFolderMap[$0] == nil }) ?? true
        {
            syncLog(.skipped, "Entry \(id) [\(r.title)]: a chapter whose book is not here — left to its book")
            return
        }
        switch (local, remote, localTomb, remoteTomb) {

        case (let l?, let r?, _, _):
            if winner(r, l) == .remote {
                syncLog(
                    .entry,
                    "Entry \(id) [\(l.title)]: remote newer (v\(r.version) vs local v\(l.version)) → stage update")
                stageOrApplyUpdate(
                    r, existing: l, localFolderMap: localFolderMap, peerUUID: remotePeerUUID,
                    // From a folder, only audio that replaces a file here holds back the rest of the record. Other audio
                    // is missing here first, and `awaitMissingAudio` asks for it.
                    waitsForAudio: manager != nil || l.localAudioState == .available)
            } else if winner(r, l) == .local {
                syncLog(.entry, "Entry \(id) [\(l.title)]: local newer (v\(l.version) vs remote v\(r.version)) → push")
                l.mergeDeletedRecordings(r.deletedRecordings)
                pushEntry(l, remote: r, peerUUID: remotePeerUUID, manager: manager)
            } else {
                syncLog(.entry, "Entry \(id) [\(l.title)]: in sync (v\(l.version))")
            }
            // Whether the file of the audio both records name is fetched or served does not depend on which record
            // is newer (decision 19).
            if manager != nil, !r.wantsAudio { requestMissingAudio(r, for: l, peerUUID: remotePeerUUID) }
            offerAudio(wantedBy: r, from: l, peerUUID: remotePeerUUID, manager: manager)
            mergePosition(remote: r, local: l)
            // A staged update has not touched the entry yet, so its audio, timings and text still agree.
            l.keepPlaceAsText()
            l.mergeFinished(at: r.finishedAt, updatedAt: r.finishedUpdatedAt)
            l.mergeAudioSource(r.audioSource, updatedAt: r.audioSourceUpdatedAt)

        case (let l?, nil, _, let rt?):
            if rt.version >= l.version {
                syncLog(
                    .deleted, "Entry \(id) [\(l.title)]: remote tombstone v\(rt.version) ≥ local v\(l.version) → delete"
                )
                DeletionService.delete(l, in: context, tombstone: false)
            } else {
                syncLog(
                    .entry,
                    "Entry \(id) [\(l.title)]: local v\(l.version) > remote tombstone v\(rt.version) → push (resurrect)"
                )
                pushEntry(l, remote: nil, peerUUID: remotePeerUUID, manager: manager)
            }

        case (nil, let r?, let lt?, _):
            if r.version > lt.version {
                syncLog(
                    .entry,
                    "Entry \(id) [\(r.title)]: remote v\(r.version) > local tombstone v\(lt.version) → stage insert (resurrect)"
                )
                stageInsert(r, peerUUID: remotePeerUUID, waitsForAudio: manager != nil)
            } else {
                syncLog(
                    .skipped,
                    "Entry \(id) [\(r.title)]: SKIPPED — local tombstone v\(lt.version) ≥ remote v\(r.version)")
            }

        case (nil, let r?, nil, _):
            syncLog(.entry, "Entry \(id) [\(r.title)]: new remote → stage insert")
            stageInsert(r, peerUUID: remotePeerUUID, waitsForAudio: manager != nil)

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

    /// The file of this entry's audio is missing here and the peer's record names the same audio: ask for it by
    /// expecting it, which is what lets it be accepted. Freed audio is not asked for until the user asks (its state
    /// is then missing). A peer that wants the file itself cannot have it to give.
    private static func requestMissingAudio(_ r: SyncManifest.EntryRecord, for l: Entry, peerUUID: UUID) {
        guard l.localAudioState == .missing, let hash = l.audioHash, r.audioHash == hash,
            pendingEntryResources[l.id] == nil
        else { return }
        syncLog(.entry, "Entry \(l.id) [\(l.title)]: audio file missing here, peer names the same audio → expect it")
        setPending(
            PendingEntry(
                record: r, peerUUID: peerUUID, isInsert: false, needsBody: false, needsAudio: true, needsTokens: false,
                audioOnly: true))
    }

    /// The peer wants the file of the audio both records name: send it if it is here, and say it is not otherwise,
    /// so the peer stops waiting. No timings go with it: they are equal on both sides. With three devices two
    /// peers may both send the file; the second is not taken.
    private static func offerAudio(
        wantedBy r: SyncManifest.EntryRecord, from l: Entry, peerUUID: UUID, manager: P2PManager?
    ) {
        guard let manager else { return }
        guard r.wantsAudio, let hash = l.audioHash, r.audioHash == hash else { return }
        let resName = "audio:\(l.id.uuidString)"
        let file = l.localAudioState == .available ? l.audioFileURL.map(AudioLibrary.file(of:)) : nil
        guard let file, FileManager.default.fileExists(atPath: file.path) else {
            sendUnavailable(resName, peerUUID: peerUUID, manager: manager)
            return
        }
        incrementSend(for: peerUUID)
        syncLog(.sent, "SyncEngine: Sending audio resource \(resName) the peer is missing")
        onSend?(resName)
        manager.sendResource(at: file, withName: resName, to: peerUUID) { err in
            Task { @MainActor in
                if let err = err { syncLog(.error, "SyncEngine: Send audio error: \(err)") }
                decrementSend(for: peerUUID, manager: manager)
            }
        }
    }

    /// Drops everything waiting for resources, as when a sync ends. For tests, which share the pending state.
    static func discardAllPending() {
        for id in Array(pendingEntryResources.keys) { discardPending(entryId: id) }
    }

    private static func discardPending(entryId: UUID) {
        if let staged = pendingEntryResources[entryId]?.audioLocalURL {
            try? FileManager.default.removeItem(at: staged)
        }
        if let staged = pendingEntryResources[entryId]?.documentFile {
            try? FileManager.default.removeItem(at: staged)
        }
        pendingEntryResources.removeValue(forKey: entryId)
        pendingReadingPlaces = pendingReadingPlaces.filter { $0.value.entryID != entryId }
    }

    private static func stageOrApplyUpdate(
        _ r: SyncManifest.EntryRecord, existing l: Entry, localFolderMap: [UUID: Folder], peerUUID: UUID,
        waitsForAudio: Bool
    ) {
        // A document entry has no body to send. A chapter whose document differs gets the peer's.
        // Imported content is immutable and travels by hash: a chapter with a document of another hash keeps its own.
        let keepsDocument = r.contentKind == .document && l.documentHash != nil && r.documentHash != l.documentHash
        if keepsDocument {
            syncLog(.skipped, "Entry \(l.id) [\(l.title)]: the peer's document differs — kept as it is")
        }
        let needsDocument = r.contentKind == .document && r.documentHash != nil && l.documentHash == nil
        let needsBody = r.contentKind != .document && l.bodyHash != r.bodyHash
        // A text edit drops generated audio (`AudioLibrary.changeText`): no hash and no size. Take that as
        // removal rather than waiting for audio that will never come. Fresh audio whose hash is still being
        // computed already has its size, and is fetched as usual.
        let removesAudio = needsBody && r.audioHash == nil && r.fileSize == nil && l.audioHash != nil
        // Freed audio is never fetched by an update, also when the peer's hash changed: the state stays freed and the
        // file comes only when the user asks (decision 19).
        let needsAudio =
            !removesAudio && l.localAudioState != .evicted && waitsForAudio
            && hashesDisagree(localHash: l.audioHash, remoteHash: r.audioHash)

        let needsTokens =
            r.tokensHash.map { $0 != l.tokensHash }
            ?? (needsAudio || (needsBody && r.audioOrigin?.isUserFile == true))

        if !needsBody && !needsDocument && !needsAudio && !needsTokens {
            // Freed audio changes without a transfer.
            switch AudioLibrary.fateOfRecording(
                of: l, text: l.projection, audioHash: r.audioHash,
                audioIsRecording: r.audioHash != nil && r.audioOrigin?.generated == nil, deleted: r.deletedRecordings)
            {
            case .givesWay:
                adoptTimingsIdentity(of: r, in: l)
                applyEntryMetadata(r, to: l, localFolderMap: localFolderMap)
            case .stays:
                applyEntryMetadata(r, to: l, localFolderMap: localFolderMap, keepsAudio: true)
                l.markAsUpdated()
            case .blocks:
                syncLog(
                    .rejected,
                    "Entry \(l.id) [\(l.title)]: the peer's copy would cost the recording here — left as it is")
            }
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
                removesAudio: removesAudio,
                needsDocument: needsDocument
            ))
    }

    /// The same timings bytes under another identity: the peer re-named them (a text edit that kept their words) and
    /// nothing else about them changed, so no transfer is needed. The identity describes the bytes, so it is taken
    /// whole, together with the text it names: until that has arrived the timings stay those of the text here.
    private static func adoptTimingsIdentity(of r: SyncManifest.EntryRecord, in l: Entry) {
        guard let hash = r.tokensHash, hash == l.tokensHash, hash != FileHashing.emptyHash,
            let version = r.tokensProjectionVersion, let text = r.tokensTextHash,
            let audio = r.tokensAudioHash, audio == r.audioHash,
            l.tokensProjectionVersion != version || l.tokensTextHash != text || l.tokensAudioHash != audio,
            // Last: it projects a Markdown text.
            TextIdentity(version: version, hash: text) == l.textIdentity
        else { return }
        l.tokensProjectionVersion = version
        l.tokensTextHash = text
        l.tokensAudioHash = audio
    }

    /// - Parameter waitsForAudio: false to take the entry with its audio missing: a folder's audio can come much later
    ///   than the text, and is then asked for by `awaitMissingAudio`.
    private static func stageInsert(_ r: SyncManifest.EntryRecord, peerUUID: UUID, waitsForAudio: Bool) {
        setPending(
            PendingEntry(
                record: r,
                peerUUID: peerUUID,
                isInsert: true,
                needsBody: r.contentKind != .document,
                needsAudio: r.audioHash != nil && waitsForAudio,
                needsTokens: r.tokensHash.map { $0 != FileHashing.emptyHash } ?? (r.audioHash != nil),
                needsDocument: r.contentKind == .document
            ))
    }

    /// - Parameter keepsAudio: a recording here stays: the record's audio is not taken.
    private static func applyEntryMetadata(
        _ r: SyncManifest.EntryRecord, to l: Entry, localFolderMap: [UUID: Folder], keepsAudio: Bool = false
    ) {
        l.title = r.title
        l.sortOrder = r.sortOrder
        l.version = r.version
        l.observedVersion = max(r.observedVersion, r.version)
        l.updatedAt = r.updatedAt
        l.mergeDeletedRecordings(r.deletedRecordings)
        if !keepsAudio {
            // The seconds were measured in the audio this entry had; name it before another is taken.
            if l.audioHash != r.audioHash { l.position.nameAudio(l.audioHash) }
            l.audioHash = r.audioHash
            l.audioOrigin = r.audioOrigin
            l.fileSize = r.fileSize
            l.reconcileLocalAudioState()
        }
        l.bodyHash = r.bodyHash
        // A chapter keeps the document it has, and the fields that describe it.
        if !(l.contentKind == .document && l.documentHash != nil && r.documentHash != l.documentHash) {
            applyContentFields(r, to: l)
        }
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
            if winner(r, l) == .remote {
                syncLog(.note, "Note \(id): remote newer (v\(r.version) vs local v\(l.version)) → update")
                applyNoteRecord(r, to: l)
                return r.entryId
            }
            takePlace(of: r, for: l, context: context)

        case (let l?, nil, _, let rt?):
            if rt.version >= l.version {
                syncLog(.deleted, "Note \(id): remote tombstone v\(rt.version) ≥ local v\(l.version) → delete")
                DeletionService.delete(l, in: context, tombstone: false)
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

    /// The same note, placed by the peer in the very text this device has now, while the place here was made in another:
    /// the peer's is exact. The place has no version of its own (`NoteAnchoring`).
    private static func takePlace(of r: SyncManifest.NoteRecord, for l: Note, context: ModelContext) {
        guard winner(r, l) == .neither,
            let identity = TextIdentity(version: r.projectionVersion, hash: r.renderedTextHash),
            identity != l.textIdentity
        else { return }
        let entryId = l.entryId
        let entry = try? context.fetch(FetchDescriptor<Entry>(predicate: #Predicate { $0.id == entryId })).first
        guard entry?.textIdentity == identity else { return }
        l.rangeLocation = r.rangeLocation
        l.rangeLength = r.rangeLength
        l.projectionVersion = r.projectionVersion
        l.renderedTextHash = r.renderedTextHash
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
                if winner(r, l) == .remote {
                    applyNoteRecord(r, to: l)
                }
                takePlace(of: r, for: l, context: context)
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
        peerUUID: UUID, manager: P2PManager?
    ) {
        guard let manager else { return }
        // A peer that has the folder has its own copy of the book; its data is never merged.
        if remote == nil { pushBook(folder, peerUUID: peerUUID, manager: manager) }
        guard folder.awaitedCoverHash == nil else {
            // The cover its record names is not here, only an older one.
            sendUnavailable("cover:\(folder.id.uuidString)", peerUUID: peerUUID, manager: manager)
            return
        }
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
        onSend?(resourceName)
        manager.sendResource(at: coverURL, withName: resourceName, to: peerUUID) { err in
            Task { @MainActor in
                if let err = err { syncLog(.error, "SyncEngine: Send cover error: \(err)") }
                decrementSend(for: peerUUID, manager: manager)
            }
        }
    }

    private static func pushEntry(
        _ entry: Entry, remote: SyncManifest.EntryRecord?,
        peerUUID: UUID, manager: P2PManager?
    ) {
        guard let manager else { return }
        let fm = FileManager.default
        let docs = fm.urls(for: .documentDirectory, in: .userDomainMask)[0]

        // Body — push if peer is missing the entry entirely, or if hashes disagree.
        // (Plan §2: heavy data on demand. nil-vs-nil "match" must not skip when peer is missing the entry.)
        let isDocument = entry.contentKind == .document
        let bodyNeeded = !isDocument && ((remote == nil) || (entry.bodyHash != remote?.bodyHash))
        if !bodyNeeded && !isDocument {
            syncLog(.skipped, "pushEntry \(entry.id) [\(entry.title)]: body hash matches — skip body")
        }
        if bodyNeeded {
            let bodyData = Data(entry.body.utf8)
            let bodyName = "body:\(entry.id.uuidString)"

            incrementSend(for: peerUUID)
            syncLog(.sent, "SyncEngine: Sending body resource \(bodyName)")
            onSend?(bodyName)
            manager.sendResource(data: bodyData, withName: bodyName, to: peerUUID) { err in
                Task { @MainActor in
                    if let err = err { syncLog(.error, "SyncEngine: Send body error: \(err)") }
                    decrementSend(for: peerUUID, manager: manager)
                }
            }
        }

        // A chapter's document goes when the peer has none of that hash: a chapter it lacks (the book it belongs to
        // included), or one whose document differs. The same hash is never sent again.
        if isDocument, remote == nil || remote?.documentHash == nil {
            if let data = entry.content?.document, FileHashing.sha256(data: data) == entry.documentHash {
                send(data, named: "doc:\(entry.id.uuidString)", to: peerUUID, manager: manager)
            } else {
                sendUnavailable("doc:\(entry.id.uuidString)", peerUUID: peerUUID, manager: manager)
            }
        } else if isDocument {
            syncLog(.skipped, "pushEntry \(entry.id) [\(entry.title)]: document hash matches — skip document")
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
                onSend?(resName)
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
            ?? (remote == nil ? hasTokens : audioNeeded || (bodyNeeded && entry.hasRecording))
        if tokensNeeded {
            let tokensData = entry.tokens ?? Data()
            let resName = "tokens:\(entry.id.uuidString)"
            incrementSend(for: peerUUID)
            syncLog(.sent, "SyncEngine: Sending tokens resource \(resName)")
            onSend?(resName)
            manager.sendResource(data: tokensData, withName: resName, to: peerUUID) { err in
                Task { @MainActor in
                    if let err = err { syncLog(.error, "SyncEngine: Send tokens error: \(err)") }
                    decrementSend(for: peerUUID, manager: manager)
                }
            }
        }
    }

    /// Tells the peer a resource it may be waiting for will not come; see `PeerConnection.unavailableFrame`.
    private static func sendUnavailable(_ resourceName: String, peerUUID: UUID, manager: P2PManager?) {
        guard let manager else { return }
        // An older peer would ignore it and keep waiting for this resource, as it always has.
        guard manager.peerSupportsUnavailable(peerUUID) else {
            syncLog(
                .waiting, "SyncEngine: \(peerUUID) cannot be told \(resourceName) is unavailable — it will keep waiting"
            )
            return
        }
        incrementSend(for: peerUUID)
        syncLog(.sent, "SyncEngine: Sending unavailable:\(resourceName)")
        onSend?("unavailable:\(resourceName)")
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
        manager: P2PManager?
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
            let data = (try? Data(contentsOf: tempURL)) ?? Data()
            try? fm.removeItem(at: tempURL)
            guard let pending = pendingEntryResources[entryId], pending.needsBody else { return }
            // The peer's text can change after it sent its manifest: this is then not the text the record describes.
            guard let text = String(data: data, encoding: .utf8),
                pending.record.bodyHash.map({ $0 == FileHashing.sha256(data: data) }) ?? true
            else {
                syncLog(.rejected, "SyncEngine: text of \(entryId) is not the one its record names — discarded")
                discardPending(entryId: entryId)
                checkCompletion(for: fromPeerUUID, manager: manager)
                return
            }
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
            // Stage the file where it was received; the destination file is only touched in flushIfComplete.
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

        case "doc":
            guard let entryId = UUID(uuidString: idStr) else {
                try? fm.removeItem(at: tempURL)
                return
            }
            receiveDocument(entryId: entryId, at: tempURL, from: fromPeerUUID, context: context, manager: manager)

        case "bookdata", "bookres":
            receiveBookFile(
                type: type, id: idStr, at: tempURL, from: fromPeerUUID, context: context, manager: manager)

        case "cover":
            guard let folderId = UUID(uuidString: idStr) else { return }
            applyCover(
                folderId: folderId, tempURL: tempURL, context: context, fromPeerUUID: fromPeerUUID, manager: manager)

        case "unavailable":
            try? fm.removeItem(at: tempURL)
            guard resourceUnavailable(idStr, from: fromPeerUUID, context: context, manager: manager) else { return }

        default:
            try? fm.removeItem(at: tempURL)
            return
        }

        completedWork[fromPeerUUID, default: 0] += 1
        updateProgress(for: fromPeerUUID, manager: manager)
    }

    /// There is no file for something this device may be waiting for. Stops waiting and keeps what is here; the next sync
    /// asks again. Only a resource still waited for counts: returns whether one was.
    @discardableResult
    static func resourceUnavailable(
        _ name: String, from fromPeerUUID: UUID, context: ModelContext, manager: P2PManager?
    ) -> Bool {
        let target = name.split(separator: ":", maxSplits: 1).map(String.init)
        // A book that cannot be had whole is not taken at all; the next sync asks again.
        if target.count == 2, ["bookdata", "bookres", "doc"].contains(target[0]),
            dropBookWaitingFor(target[0], target[1], peer: fromPeerUUID)
        {
            checkCompletion(for: fromPeerUUID, manager: manager)
            return false
        }
        guard target.count == 2, let id = UUID(uuidString: target[1]) else { return false }
        // Only from the peer supplying it: another peer may be sending the same resource.
        if target[0] == "audio", let pending = pendingEntryResources[id], pending.peerUUID == fromPeerUUID,
            pending.needsAudio, !pending.audioReceived
        {
            if pending.isInsert {
                // A new entry comes without its audio, which is then missing here, rather than not at all.
                syncLog(.warning, "SyncEngine: \(fromPeerUUID) has no audio for \(id) — taken without it")
                pendingEntryResources[id]?.needsAudio = false
                flushIfComplete(entryId: id, context: context, manager: manager, fromPeerUUID: fromPeerUUID)
            } else if manager == nil, !pending.audioOnly, pending.bookID != nil || !pending.record.audioIsShared {
                // Nobody has published this audio, and it may never come: the entry's other changes do not wait.
                syncLog(.warning, "SyncEngine: the audio of \(id) is not shared — taken without it")
                pendingEntryResources[id]?.needsAudio = false
                pendingEntryResources[id]?.removesAudio = true
                flushIfComplete(entryId: id, context: context, manager: manager, fromPeerUUID: fromPeerUUID)
            } else {
                syncLog(.warning, "SyncEngine: \(fromPeerUUID) has no audio for \(id) — entry left as it is")
                discardPending(entryId: id)
            }
        } else if ["body", "tokens"].contains(target[0]), let pending = pendingEntryResources[id],
            pending.peerUUID == fromPeerUUID
        {
            syncLog(.warning, "SyncEngine: no \(target[0]) for \(id) — entry left as it is")
            discardPending(entryId: id)
        } else if target[0] == "cover", pendingFolderCovers[id]?.peerUUID == fromPeerUUID {
            // The folder remembers which cover it lacks (`awaitedCoverHash`), so the next sync asks again.
            syncLog(.warning, "SyncEngine: \(fromPeerUUID) has no cover for folder \(id) — cover left as it is")
            pendingFolderCovers.removeValue(forKey: id)
        } else {
            return false
        }
        checkCompletion(for: fromPeerUUID, manager: manager)
        return true
    }

    // Resource names carry the entry ID only. Identify the container from its header.
    static func audioDestination(for file: URL, id: UUID, in directory: URL) throws -> URL {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        let isCAF = try handle.read(upToCount: 4) == Data("caff".utf8)
        return directory.appendingPathComponent(id.uuidString).appendingPathExtension(isCAF ? "caf" : "m4a")
    }

    // MARK: - Atomic apply for entries

    /// The file of audio missing here has arrived. It is taken only if it is the audio this entry names (its hash is
    /// checked) and the entry still lacks it; nothing else of the entry changes, and no version moves.
    private static func installFetchedAudio(_ pending: PendingEntry, for entry: Entry?, context: ModelContext) {
        guard let entry, entry.localAudioState == .missing, let hash = entry.audioHash,
            hash == pending.record.audioHash, let file = pending.audioLocalURL,
            let tokens = entry.tokens, entry.timingsAreCurrent,
            (try? FileHashing.sha256(url: file)) == hash
        else {
            syncLog(.rejected, "SyncEngine: fetched audio for \(pending.record.id) is not the audio wanted — discarded")
            return
        }
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        do {
            try AudioLibrary.install(
                file, as: try audioDestination(for: file, id: entry.id, in: docs), in: entry, tokens: tokens,
                timingsIdentity: entry.textIdentity, hash: hash, update: { _ in }, commit: { try save(context) })
        } catch {
            syncLog(.error, "SyncEngine: Failed to install fetched audio for \(entry.id): \(error)")
            noteFailure(error)
        }
    }

    /// The text the entry has once `pending` is applied.
    private static func textAfterApplying(_ pending: PendingEntry, to existing: Entry?, document: Data?)
        -> TextProjection
    {
        let r = pending.record
        if r.contentKind == .document {
            // A chapter keeps the document it has.
            if let existing, existing.documentHash != nil { return existing.projection }
            return document.flatMap { try? DocumentCodec.decode($0).projection() } ?? .emptyProjection
        }
        if pending.needsBody { return MarkdownProjection.make(body: pending.bodyText) }
        return existing?.projection ?? .emptyProjection
    }

    private static func flushIfComplete(entryId: UUID, context: ModelContext, manager: P2PManager?, fromPeerUUID: UUID)
    {
        guard let pending = pendingEntryResources[entryId] else { return }
        // A chapter of a book arriving whole is applied after the book.
        if let bookID = pending.bookID, pendingBooks[bookID] != nil {
            syncLog(.waiting, "SyncEngine: Entry \(entryId) waiting for its book \(bookID)...")
            return
        }
        guard pending.isComplete else {
            syncLog(.waiting, "SyncEngine: Entry \(entryId) waiting for more resources...")
            return
        }
        syncLog(.completed, "SyncEngine: Entry \(entryId) resources complete, flushing to DB")
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let r = pending.record

        // Update path: resolve the local entry first. If it was deleted locally meanwhile, bail out
        // before any file is installed (otherwise the destination file would be left orphaned).
        // An insert whose entry appeared meanwhile (a backup restore) would overwrite it; the next merge
        // compares the two as usual.
        let desc = FetchDescriptor<Entry>(predicate: #Predicate { $0.id == entryId })
        let existingEntry = try? context.fetch(desc).first
        guard pending.isInsert == (existingEntry == nil) else {
            discardPending(entryId: entryId)
            checkCompletion(for: fromPeerUUID, manager: manager)
            return
        }

        if pending.audioOnly {
            installFetchedAudio(pending, for: existingEntry, context: context)
            discardPending(entryId: entryId)
            checkCompletion(for: fromPeerUUID, manager: manager)
            return
        }

        // The user can have edited the entry while its resources were on their way: that edit is newer now.
        if let existingEntry, winner(r, existingEntry) != .remote {
            syncLog(.skipped, "SyncEngine: Entry \(entryId) changed here meanwhile — left as it is")
            discardPending(entryId: entryId)
            checkCompletion(for: fromPeerUUID, manager: manager)
            return
        }

        var documentData: Data?
        if pending.needsDocument {
            guard let file = pending.documentFile, let data = try? Data(contentsOf: file) else {
                discardPending(entryId: entryId)
                checkCompletion(for: fromPeerUUID, manager: manager)
                return
            }
            documentData = data
        }

        let projection = textAfterApplying(pending, to: existingEntry, document: documentData)
        let text = AudioLibrary.TimedText(projection)
        var keptTimings: Data?
        if let existingEntry {
            switch AudioLibrary.fateOfRecording(
                of: existingEntry, text: projection, audioHash: r.audioHash,
                audioIsRecording: r.audioHash != nil && r.audioOrigin?.generated == nil, deleted: r.deletedRecordings)
            {
            case .givesWay: break
            case .stays(let timings): keptTimings = timings
            case .blocks:
                syncLog(
                    .rejected,
                    "SyncEngine: Entry \(entryId): the peer's copy would cost the recording here — left as it is")
                discardPending(entryId: entryId)
                checkCompletion(for: fromPeerUUID, manager: manager)
                return
            }
        }

        // All-or-nothing: audio is installed before the DB is touched. If that fails, leave the entry
        // (and its version) untouched so the next merge sees "remote newer"/"new remote" and retries.
        var staged: (file: URL, destination: URL, hash: String)?
        if pending.needsAudio, keptTimings == nil {
            guard let file = pending.audioLocalURL else {
                discardPending(entryId: entryId)
                checkCompletion(for: fromPeerUUID, manager: manager)
                return
            }
            // The peer's audio can change after it sent its manifest: its timings would then belong to other audio.
            guard let hash = r.audioHash, (try? FileHashing.sha256(url: file)) == hash else {
                syncLog(.rejected, "SyncEngine: audio of \(entryId) is not the one its record names — discarded")
                discardPending(entryId: entryId)
                checkCompletion(for: fromPeerUUID, manager: manager)
                return
            }
            do {
                staged = (file, try audioDestination(for: file, id: entryId, in: docs), hash)
            } catch {
                syncLog(.error, "SyncEngine: Cannot read received audio: \(error)")
                discardPending(entryId: entryId)
                checkCompletion(for: fromPeerUUID, manager: manager)
                return
            }
        }

        // The entry's audio, here or on another device, never comes without the timings of its text: checked before
        // anything changes.
        let tokens = pending.isInsert || pending.needsTokens ? pending.tokensData : existingEntry?.tokens
        let timingsIdentity = TextIdentity(version: r.tokensProjectionVersion, hash: r.tokensTextHash)
        if r.audioHash != nil, keptTimings == nil {
            do {
                guard r.tokensAudioHash == r.audioHash else { throw AudioLibrary.UnusableTimings.noWords }
                try AudioLibrary.requireUsable(tokens, identity: timingsIdentity, for: text)
            } catch {
                syncLog(
                    .rejected, "SyncEngine: Entry \(entryId): its timings do not fit its text and audio — left as it is"
                )
                discardPending(entryId: entryId)
                checkCompletion(for: fromPeerUUID, manager: manager)
                return
            }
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
                entry.audioOrigin = r.audioOrigin
                entry.deletedRecordings = r.deletedRecordings
                entry.reconcileLocalAudioState()
                entry.mergeAudioSource(r.audioSource, updatedAt: r.audioSourceUpdatedAt)
                entry.bodyHash =
                    r.contentKind == .document ? r.bodyHash : r.bodyHash ?? FileHashing.sha256(string: pending.bodyText)
                entry.fileSize = r.fileSize
                entry.finishedAt = r.finishedAt
                entry.finishedUpdatedAt = r.finishedUpdatedAt
                applyContentFields(r, to: entry)
                if let documentData { entry.setDocument(documentData) }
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
                if keptTimings != nil {
                    syncLog(.entry, "SyncEngine: Entry \(entryId): the recording here stays, with the peer's text")
                    entry.keepPlaceAsText()
                } else if pending.removesAudio {
                    syncLog(
                        .audioDropped,
                        "SyncEngine: Entry \(entryId): peer's text edit dropped its audio — removing ours")
                    AudioLibrary.removeAudio(from: entry)
                }
                applyEntryMetadata(r, to: entry, localFolderMap: folderMap, keepsAudio: keptTimings != nil)
                if let documentData { entry.setDocument(documentData) }

                if pending.needsBody {
                    entry.replaceBody(pending.bodyText)
                    entry.bodyHash = r.bodyHash ?? FileHashing.sha256(string: pending.bodyText)
                }
                if let keptTimings {
                    entry.setTimings(
                        keptTimings, projectionVersion: text.identity.version, textHash: text.identity.hash,
                        audioHash: entry.audioHash)
                    // Newer than the peer's record, so that the recording reaches the other devices.
                    entry.markAsUpdated()
                } else if pending.needsTokens {
                    entry.setTimings(
                        pending.tokensData, projectionVersion: r.tokensProjectionVersion,
                        textHash: r.tokensTextHash, audioHash: r.tokensAudioHash)
                } else if pending.removesAudio, r.audioHash != nil {
                    // The same timings under audio that is not here yet: they went with the old audio.
                    entry.setTimings(
                        tokens, projectionVersion: r.tokensProjectionVersion, textHash: r.tokensTextHash,
                        audioHash: r.tokensAudioHash)
                } else {
                    adoptTimingsIdentity(of: r, in: entry)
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
        if let staged, let tokens, let timingsIdentity {
            do {
                try AudioLibrary.install(
                    staged.file, as: staged.destination, in: entry, tokens: tokens, timingsIdentity: timingsIdentity,
                    text: text, hash: staged.hash, update: apply)
            } catch {
                syncLog(.error, "SyncEngine: Failed to install audio for \(entryId): \(error)")
                noteFailure(error)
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

        saveOrNote(context)
        // The chapter is applied, so the place that waited for it can be judged against its text identity.
        if let folder = entry.folder, let place = pendingReadingPlaces[folder.id], place.entryID == entryId {
            pendingReadingPlaces.removeValue(forKey: folder.id)
            if folder.mergeReadingPlace(place) { saveOrNote(context) }
        }
        discardPending(entryId: entryId)
        checkCompletion(for: fromPeerUUID, manager: manager)
    }

    private static func applyCover(
        folderId: UUID, tempURL: URL, context: ModelContext, fromPeerUUID: UUID, manager: P2PManager?
    ) {
        let fm = FileManager.default
        let docs = fm.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let coversDir = docs.appendingPathComponent("Covers")
        try? fm.createDirectory(at: coversDir, withIntermediateDirectories: true)

        let desc = FetchDescriptor<Folder>(predicate: #Predicate { $0.id == folderId })
        guard let folder = try? context.fetch(desc).first else {
            // The cover of a book arriving whole may come before the book: keep it for when the book is in.
            if pendingBooks[folderId] != nil {
                if let previous = pendingBooks[folderId]?.coverFile, previous != tempURL {
                    try? fm.removeItem(at: previous)
                }
                pendingBooks[folderId]?.coverFile = tempURL
                return
            }
            try? fm.removeItem(at: tempURL)
            pendingFolderCovers.removeValue(forKey: folderId)
            checkCompletion(for: fromPeerUUID, manager: manager)
            return
        }

        defer {
            try? fm.removeItem(at: tempURL)
            pendingFolderCovers.removeValue(forKey: folderId)
            checkCompletion(for: fromPeerUUID, manager: manager)
        }
        // The folder can have taken another cover since: the user's, or a later record's.
        guard let hash = folder.awaitedCoverHash, (try? FileHashing.sha256(url: tempURL)) == hash else {
            syncLog(.rejected, "SyncEngine: the cover of folder \(folderId) is not the one awaited — discarded")
            return
        }
        // A new name: views show the image by its name and would keep the old one.
        let fileName = "\(UUID().uuidString).jpg"
        do {
            try fm.moveItem(at: tempURL, to: coversDir.appendingPathComponent(fileName))
        } catch {
            syncLog(.error, "SyncEngine: could not keep the cover of folder \(folderId): \(error)")
            noteFailure(error)
            return
        }
        let replaced = folder.coverImageName
        folder.coverImageName = fileName
        folder.coverHash = hash
        folder.awaitedCoverHash = nil
        do {
            try save(context)
            if let replaced { CoverImageManager.shared.deleteImage(named: replaced) }
        } catch {
            syncLog(.error, "SyncEngine: could not save the cover of folder \(folderId): \(error)")
            noteFailure(error)
        }
    }

    // MARK: - Helpers

    private static func hashesDisagree(localHash: String?, remoteHash: String?) -> Bool {
        return localHash != remoteHash
    }
}
