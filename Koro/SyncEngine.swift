import BookImport
import Foundation
import SwiftData

/// Merges what another device published into the library: see "Merge rules" in docs/icloud-sync.md. In the comments here
/// that device is the peer.
@MainActor
enum SyncEngine {

    // MARK: - Pending resource tracking

    /// What one sync has staged and waits for. Every run has its own (`separately`), since it waits for downloads while
    /// anything else may run.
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
        /// The first failure to write into the library, until `throwFailure` takes it.
        var failure: (any Error)?
        /// Files the library names no more, deleted once that is saved: until then the store still has the old names.
        var replacedFiles: [URL] = []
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
    /// Tests point it at a temporary directory.
    static var bookStorage: BookStorage {
        get { session.bookStorage }
        set { session.bookStorage = newValue }
    }

    fileprivate struct PendingCover {
        /// The peer whose record names the cover, and who sends it.
        let deviceID: UUID
        let hash: String
    }

    /// Called before the library is read; tests make it throw, each for its own task.
    @TaskLocal static var willRead: (@MainActor () throws -> Void)?
    /// Called before a merge saves the library; tests make it throw.
    static var willSave: (() throws -> Void)?

    fileprivate struct PendingEntry {
        let record: SyncManifest.EntryRecord
        /// The peer whose manifest staged it, and who sends its resources.
        let deviceID: UUID
        let isInsert: Bool  // true → create new Entry; false → update existing
        let needsBody: Bool
        /// Cleared when nobody shared the file.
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
        /// The hash of that file.
        var receivedAudioHash: String?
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
        let deviceID: UUID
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
        var coverFile: (url: URL, hash: String)?

        var requiredResources: Set<String> { Set(payload?.resources.map(\.hash) ?? []) }

        var isComplete: Bool {
            payload != nil && documents.count == chapters.count && Set(resources.keys) == requiredResources
        }

        /// Everything staged, to be removed when the book is applied or dropped.
        var stagedFiles: [URL] {
            Array(documents.values) + Array(resources.values) + [coverFile?.url].compactMap { $0 }
        }
    }

    // MARK: - Main merge entry point

    /// Merges the manifest another device published in the sync folder. What the merge waits for is
    /// in `needs(from:)`; each is answered with `handleReceivedResource`, or `resourceUnavailable` to go on without it.
    static func merge(published remote: SyncManifest, by deviceID: UUID, context: ModelContext) throws {
        do {
            session.failure = nil
            syncLog(.merge, "SyncEngine: Starting merge with device \(deviceID)")
            try mergeManifest(remote, from: deviceID, context: context)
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

    /// A failed read is never taken for "no such record": what depends on it is held back, for the next sync.
    private static func read<T>(_ descriptor: FetchDescriptor<T>, _ context: ModelContext) throws -> [T] {
        try willRead?()
        return try context.fetch(descriptor)
    }

    private static func entry(_ id: UUID, _ context: ModelContext) throws -> Entry? {
        try read(FetchDescriptor<Entry>(predicate: #Predicate { $0.id == id }), context).first { !$0.isDeleted }
    }

    private static func folder(_ id: UUID, _ context: ModelContext) throws -> Folder? {
        try read(FetchDescriptor<Folder>(predicate: #Predicate { $0.id == id }), context).first { !$0.isDeleted }
    }

    /// Keeps a failure to read what `id` is applied to for `throwFailure`.
    private static func noteFailedRead(_ error: any Error, of id: UUID) {
        syncLog(.error, "SyncEngine: The library could not be read for \(id): \(error) — left for the next sync")
        noteFailure(error)
    }

    private static func save(_ context: ModelContext) throws {
        try willSave?()
        try OwnSave.perform { try context.save() }
        for file in session.replacedFiles { try? FileManager.default.removeItem(at: file) }
        session.replacedFiles = []
    }

    private static func discardAfterSave(_ file: URL) { session.replacedFiles.append(file) }

    private static func discardCoverAfterSave(_ name: String?) {
        if let file = CoverImageManager.shared.getURL(for: name) { discardAfterSave(file) }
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
        for (id, book) in pendingBooks where book.deviceID == deviceID {
            if book.payload == nil { add("bookdata:\(id.uuidString)", book.record.bookDataHash) }
            for chapter in book.chapters where book.documents[chapter.id] == nil {
                add("doc:\(chapter.id.uuidString)", chapter.documentHash)
            }
            for hash in book.requiredResources where book.resources[hash] == nil {
                add("bookres:\(id.uuidString):\(hash)", hash)
            }
        }
        for (id, entry) in pendingEntryResources where entry.deviceID == deviceID {
            if entry.needsBody, !entry.bodyReceived { add("body:\(id.uuidString)", entry.record.bodyHash) }
            if entry.needsDocument, !entry.documentReceived { add("doc:\(id.uuidString)", entry.record.documentHash) }
            if entry.needsTokens, !entry.tokensReceived { add("tokens:\(id.uuidString)", entry.record.tokensHash) }
            if entry.needsAudio, !entry.audioReceived, let hash = entry.record.audioHash {
                audio.append(
                    Need(name: "audio:\(id.uuidString)", hash: hash, isShared: entry.record.audioIsShared))
            }
        }
        for (id, cover) in pendingFolderCovers where cover.deviceID == deviceID && pendingBooks[id]?.coverFile == nil {
            add("cover:\(id.uuidString)", cover.hash)
        }
        return needs.sorted { $0.name < $1.name } + audio.sorted { $0.name < $1.name }
    }

    /// Waits for the files of audio that is missing here and that the manifest names too.
    static func awaitMissingAudio(in remote: SyncManifest, from deviceID: UUID, context: ModelContext) throws {
        let entries = Dictionary(
            try context.fetch(FetchDescriptor<Entry>()).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for record in remote.entries {
            if let entry = entries[record.id] { requestMissingAudio(record, for: entry, deviceID: deviceID) }
        }
    }

    /// Drops what the merge of the device's manifest still waits for. The next merge asks for it again.
    static func discard(from deviceID: UUID) {
        for (id, book) in pendingBooks where book.deviceID == deviceID {
            syncLog(.warning, "SyncEngine: book \(id) is not complete — left for the next sync")
            discardPendingBook(id)
        }
        for (id, entry) in pendingEntryResources where entry.deviceID == deviceID { discardPending(entryId: id) }
        for (id, cover) in pendingFolderCovers where cover.deviceID == deviceID {
            pendingFolderCovers.removeValue(forKey: id)
        }
    }

    /// - Throws: when the library cannot be read, before anything changes but the books deleted first, or cannot be saved.
    ///   A library that cannot be read must never be taken for an empty one.
    private static func mergeManifest(
        _ remote: SyncManifest, from deviceID: UUID, context: ModelContext
    ) throws {
        let notes = noteIDs(try read(FetchDescriptor<Note>(), context))
        _ = try read(FetchDescriptor<Entry>(), context)
        _ = try read(FetchDescriptor<Tombstone>(), context)
        // A book the peer deleted goes first, with nothing else pending in the context (see `DeletionService`).
        let keptBooks = try deleteBooksDeleted(by: remote, notes: notes, context: context)
        // Every read of the merge is here: one that failed later would leave a part of the merge in the context.
        let localFolders = try read(FetchDescriptor<Folder>(), context)
        let localEntries = try read(FetchDescriptor<Entry>(), context)
        let localTombstones = try read(FetchDescriptor<Tombstone>(), context)
        let allNotes = try read(FetchDescriptor<Note>(), context)
        let localNoteIDs = noteIDs(allNotes)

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

        // Folders deleted elsewhere that are open here: what is in them waits too.
        var heldFolders: Set<UUID> = []
        for id in allFolderIDs {
            processFolderDiff(
                id: id,
                local: localFolderMap[id], remote: remoteFolderMap[id], remoteManifest: remote,
                localTomb: localTombstoneMap[id], remoteTomb: remoteTombstoneMap[id],
                context: context,
                notes: localNoteIDs,
                localFolderMap: &localFolderMap,
                localCoverByHash: localCoverByHash,
                heldFolders: &heldFolders,
                from: deviceID
            )
        }

        // The chapters of the books that arrive whole, by chapter.
        var bookOfChapter: [UUID: UUID] = [:]
        for (bookID, book) in pendingBooks {
            for chapter in book.chapters { bookOfChapter[chapter.id] = bookID }
        }

        for id in allEntryIDs where bookOfChapter[id] == nil {
            if let entry = localEntryMap[id], !entry.isDeleted, remoteEntryMap[id] == nil,
                let tombstone = remoteTombstoneMap[id], tombstone.version >= entry.version,
                let folder = entry.folder, let deletion = remoteTombstoneMap[folder.id]
            {
                if heldFolders.contains(folder.id) {
                    entry.outranksWhenEdited(tombstone.version)
                    continue
                }
                if deletion.version < folder.version {
                    // The folder was changed here after that deletion and stays: not empty, on any device.
                    syncLog(.entry, "Entry \(id) [\(entry.title)]: its folder outranks the deletion → stays with it")
                    entry.outranksWhenEdited(tombstone.version)
                    entry.markAsUpdated()
                    continue
                }
            }
            processEntryDiff(
                id: id,
                local: localEntryMap[id], remote: remoteEntryMap[id],
                localTomb: localTombstoneMap[id], remoteTomb: remoteTombstoneMap[id],
                context: context,
                notes: localNoteIDs,
                localFolderMap: localFolderMap,
                from: deviceID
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
                takeReadingPlace(of: folder, record.readingPlace)
            }
        }

        // Notes — after entries, so entry deletions (and the notes they take along) have happened
        // and resurrected entries are already staged in pendingEntryResources.
        context.processPendingChanges()
        let localNotes = allNotes.filter { !$0.isDeleted }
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
                localEntryMap: localEntryMap, context: context
            ) {
                entriesWithAppliedNotes.insert(entryId)
            }
        }
        // Applied notes carry ranges into the peer's body; anchor them to ours (equal bodies → no-op).
        NoteAnchoring.reanchorNotes(ofEntries: entriesWithAppliedNotes, in: context)
        // With what was inserted above: notes that came, and tombstones written with a deleted folder.
        let inserted = context.insertedModelsArray
        let notesNow = localNotes + inserted.compactMap { $0 as? Note }
        let liveIDs = Set(
            notesNow.filter { !$0.isDeleted }.map(\.id) + localEntries.filter { !$0.isDeleted }.map(\.id)
                + localFolderMap.values.filter { !$0.isDeleted }.map(\.id))

        // Tombstone sync. What came back dropped its own.
        let tombstones = Dictionary(
            (localTombstones + inserted.compactMap { $0 as? Tombstone }).filter { !$0.isDeleted }.map { ($0.id, $0) },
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
        syncLog(
            .summary,
            "SyncEngine: Merge done. pendingEntries=\(pendingEntryResources.count) pendingBooks=\(pendingBooks.count) pendingCovers=\(pendingFolderCovers.count)"
        )
    }

    // MARK: - Books

    /// Deletes the books the peer deleted, before anything else in the merge changes the context: a failed save
    /// of a deletion rolls the context back, which must not take other changes with it. Returns the ids of the
    /// books that stay (a failed deletion) and of their chapters, so nothing else of the merge touches them.
    private static func deleteBooksDeleted(
        by remote: SyncManifest, notes: [UUID: [UUID]], context: ModelContext
    ) throws -> Set<UUID> {
        let tombstones = Dictionary(
            remote.tombstones.filter { $0.entityType == "folder" }.map { ($0.id, $0) }, uniquingKeysWith: { $1 })
        let remoteFolders = Set(remote.folders.map(\.id))
        var kept: Set<UUID> = []
        for folder in try read(FetchDescriptor<Folder>(), context) where folder.hasImportedBook {
            guard let tombstone = tombstones[folder.id], !remoteFolders.contains(folder.id),
                tombstone.version >= folder.version
            else { continue }
            let chapters = folder.entries.map(\.id)
            if isInUse(folder, notes: notes) {
                let versions = Dictionary(
                    remote.tombstones.map { ($0.id, $0.version) }, uniquingKeysWith: { max($0, $1) })
                folder.outranksWhenEdited(tombstone.version)
                for chapter in folder.entries { chapter.outranksWhenEdited(versions[chapter.id] ?? 0) }
                kept.insert(folder.id)
                kept.formUnion(chapters)
                continue
            }
            syncLog(.deleted, "Book \(folder.id) [\(folder.name)]: deleted on the peer → delete with its files")
            // Stored with the deletion: the rest of the merge can still fail, and an old manifest of another device would
            // then bring the book back.
            let deleted = Set([folder.id] + chapters)
            let theirs = remote.tombstones.filter { deleted.contains($0.id) }.map {
                Tombstone(id: $0.id, entityType: $0.entityType, deletedAt: $0.deletedAt, version: $0.version)
            }
            do {
                try DeletionService.delete(folder, in: context, books: bookStorage, tombstones: theirs)
            } catch {
                syncLog(.error, "SyncEngine: could not delete book \(folder.id): \(error) — kept")
                noteFailure(error)
                kept.insert(folder.id)
                kept.formUnion(chapters)
            }
        }
        return kept
    }

    /// Whether a screen shows the folder or something in it: its deletion then waits (`ItemsInUse`).
    /// - Parameter notes: the ids of the library's notes, by entry.
    private static func isInUse(_ folder: Folder, notes: [UUID: [UUID]]) -> Bool {
        let entries = folder.entries.map(\.id)
        guard ItemsInUse.shared.holdBack([folder.id] + entries + entries.flatMap { notes[$0] ?? [] }) else {
            return false
        }
        syncLog(.waiting, "Folder \(folder.id) [\(folder.name)]: deleted elsewhere, open here — left for later")
        return true
    }

    private static func noteIDs(_ notes: [Note]) -> [UUID: [UUID]] {
        Dictionary(grouping: notes, by: \.entryId).mapValues { $0.map(\.id) }
    }

    private static func isInUse(_ entry: Entry, notes: [UUID: [UUID]]) -> Bool {
        let id = entry.id
        guard ItemsInUse.shared.holdBack([id] + (notes[id] ?? [])) else { return false }
        syncLog(.waiting, "Entry \(id) [\(entry.title)]: deleted elsewhere, open here — left for later")
        return true
    }

    /// Registers a book that is not here. Its chapters and their documents are the peer's; nothing enters the
    /// library until `applyBook`.
    private static func stageBook(
        _ r: SyncManifest.FolderRecord, in remote: SyncManifest, localCoverByHash: [String: String], deviceID: UUID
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
            withMedia.insert(chapter.id)
            setPending(
                PendingEntry(
                    record: chapter, deviceID: deviceID, isInsert: false, needsBody: false, needsAudio: false,
                    needsTokens: needsTokens, bookID: r.id))
        }
        pendingBooks[r.id] = PendingBook(
            record: r, deviceID: deviceID, chapters: chapters, chaptersWithMedia: withMedia)
        if let hash = r.coverHash, localCoverByHash[hash] == nil {
            pendingFolderCovers[r.id] = PendingCover(deviceID: deviceID, hash: hash)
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
    }

    /// Takes a staged file of a book: the payload, a document or a resource, each checked against its hash.
    /// A file that does not match drops the whole book.
    private static func receiveBookFile(
        type: String, id: String, at tempURL: URL, hash: String, from deviceID: UUID, context: ModelContext
    ) {
        let fm = FileManager.default
        func reject(_ bookID: UUID, _ why: String) {
            syncLog(.rejected, "SyncEngine: book \(bookID): \(why) — the whole book is dropped")
            try? fm.removeItem(at: tempURL)
            discardPendingBook(bookID)
        }
        switch type {
        case "bookdata":
            guard let bookID = UUID(uuidString: id), let book = pendingBooks[bookID], book.deviceID == deviceID,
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
            applyBookIfComplete(bookID, context: context)

        case "bookres":
            let parts = id.split(separator: ":", maxSplits: 1).map(String.init)
            guard parts.count == 2, let bookID = UUID(uuidString: parts[0]), let book = pendingBooks[bookID],
                book.deviceID == deviceID, book.requiredResources.contains(parts[1]), book.resources[parts[1]] == nil
            else { return discardUnrequested(tempURL, type, id) }
            guard hash == parts[1] else {
                return reject(bookID, "a resource does not match its hash")
            }
            pendingBooks[bookID]?.resources[parts[1]] = tempURL
            applyBookIfComplete(bookID, context: context)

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
            guard let bookID, let book = pendingBooks[bookID], book.deviceID == peer else { return false }
            syncLog(.warning, "SyncEngine: \(peer) has no \(type) for book \(bookID) — the book is not taken")
            discardPendingBook(bookID)
            return true
        default:
            guard let entryID = UUID(uuidString: id) else { return false }
            if let bookID = pendingBooks.first(where: { $0.value.chapters.contains { $0.id == entryID } })?.key,
                pendingBooks[bookID]?.deviceID == peer
            {
                syncLog(.warning, "SyncEngine: \(peer) has no document for \(entryID) — book \(bookID) is not taken")
                discardPendingBook(bookID)
                return true
            }
            if let pending = pendingEntryResources[entryID], pending.deviceID == peer, pending.needsDocument,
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
        entryId: UUID, at tempURL: URL, hash: String, from deviceID: UUID, context: ModelContext
    ) {
        let fm = FileManager.default
        if let bookID = pendingBooks.first(where: { $0.value.chapters.contains { $0.id == entryId } })?.key,
            let book = pendingBooks[bookID], book.deviceID == deviceID, book.documents[entryId] == nil,
            let chapter = book.chapters.first(where: { $0.id == entryId })
        {
            guard hash == chapter.documentHash else {
                syncLog(.rejected, "SyncEngine: book \(bookID): the document of \(entryId) does not match its hash")
                try? fm.removeItem(at: tempURL)
                discardPendingBook(bookID)
                return
            }
            pendingBooks[bookID]?.documents[entryId] = tempURL
            applyBookIfComplete(bookID, context: context)
            return
        }
        guard let pending = pendingEntryResources[entryId], pending.needsDocument, pending.deviceID == deviceID,
            !pending.documentReceived
        else { return discardUnrequested(tempURL, "doc", entryId.uuidString) }
        guard hash == pending.record.documentHash else {
            syncLog(.rejected, "SyncEngine: the document of \(entryId) does not match its hash — entry left as it is")
            try? fm.removeItem(at: tempURL)
            discardPending(entryId: entryId)
            return
        }
        if let previous = pending.documentFile, previous != tempURL { try? fm.removeItem(at: previous) }
        pendingEntryResources[entryId]?.documentReceived = true
        pendingEntryResources[entryId]?.documentFile = tempURL
        flushIfComplete(entryId: entryId, context: context)
    }

    private static func applyBookIfComplete(
        _ id: UUID, context: ModelContext
    ) {
        guard let book = pendingBooks[id], book.isComplete, let payload = book.payload else {
            syncLog(.waiting, "SyncEngine: Book \(id) waiting for more resources...")
            return
        }
        syncLog(.completed, "SyncEngine: Book \(id) complete and verified, applying")
        let r = book.record

        // It appeared meanwhile (a backup restore): the next merge compares the two as usual.
        do {
            guard try folder(id, context) == nil else {
                discardPendingBook(id)
                return
            }
        } catch {
            // Apart from the failures below: a book that is here can still have its files in staging.
            noteFailedRead(error, of: id)
            discardPendingBook(id)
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
                try read(FetchDescriptor<Folder>(), work).compactMap { f -> (String, String)? in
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
            for tombstone in try read(FetchDescriptor<Tombstone>(), work)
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
            apply(try deferredNotes(book.notes, context: work), to: inserted, context: work)
            NoteAnchoring.reanchorNotes(ofEntries: Set(inserted.map(\.id)), in: work)
            try save(work)
        } catch {
            syncLog(.error, "SyncEngine: Book \(id) could not be saved: \(error) — nothing of it was kept")
            noteFailure(error)
            try? FileManager.default.removeItem(at: storage.stagingDirectory(of: id))
            discardPendingBook(id)
            return
        }
        storage.finish(id)

        // The book is in. Its place needs the chapters, and the cover may have arrived first.
        do {
            if let folder = try folder(id, context) {
                takeReadingPlace(of: folder, r.readingPlace)
                saveOrNote(context)
            }
        } catch {
            noteFailedRead(error, of: id)
        }
        let coverFile = book.coverFile
        let chapters = book.chapters.map(\.id)
        pendingBooks.removeValue(forKey: id)
        for url in book.stagedFiles where url != coverFile?.url { try? FileManager.default.removeItem(at: url) }
        if let coverFile {
            applyCover(folderId: id, tempURL: coverFile.url, hash: coverFile.hash, context: context)
        }
        // Chapters whose audio or timings arrived before the book can be applied now.
        for chapterID in chapters where pendingEntryResources[chapterID]?.bookID == id {
            flushIfComplete(entryId: chapterID, context: context)
        }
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

    /// Takes the peer's reading place if it is newer, and tells whose place stays: nothing else in the log does.
    @discardableResult
    private static func takeReadingPlace(of folder: Folder, _ theirs: BookReadingPlace?) -> Bool {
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

    // MARK: - Which record wins

    nonisolated enum Winner { case remote, local, neither }

    /// The same answer on every device, whichever merges first: the higher version, then the later date, then the
    /// greater contents. A tombstone of the same version or a higher one wins over any live record.
    nonisolated static func winner(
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
    // version (a cover, audio, a chapter's document, a re-anchored range) would make one side win at every sync. The
    // records' side is `SyncRecord.compared`.

    private static func winner(_ r: SyncManifest.FolderRecord, _ l: Folder) -> Winner {
        winner(remote: (r.version, r.updatedAt), local: (l.version, l.updatedAt)) {
            (
                r.compared,
                [l.name, l.iconName, "\(l.sortOrder)", l.kind.rawValue, l.language ?? "", l.folderDescription ?? ""]
            )
        }
    }

    private static func winner(_ r: SyncManifest.EntryRecord, _ l: Entry) -> Winner {
        winner(remote: (r.version, r.updatedAt), local: (l.version, l.updatedAt)) {
            (
                r.compared,
                [l.title, "\(l.sortOrder)", l.folder?.id.uuidString ?? "", l.bodyHash ?? ""]
            )
        }
    }

    private static func winner(_ r: SyncManifest.NoteRecord, _ l: Note) -> Winner {
        winner(remote: (r.version, r.updatedAt), local: (l.version, l.updatedAt)) {
            (r.compared, [l.entryId.uuidString, l.quote, l.comment])
        }
    }

    // MARK: - Folder diff

    private static func processFolderDiff(
        id: UUID, local: Folder?, remote: SyncManifest.FolderRecord?, remoteManifest: SyncManifest,
        localTomb: Tombstone?, remoteTomb: SyncManifest.TombstoneRecord?,
        context: ModelContext,
        notes: [UUID: [UUID]],
        localFolderMap: inout [UUID: Folder],
        localCoverByHash: [String: String],
        heldFolders: inout Set<UUID>,
        from deviceID: UUID
    ) {
        switch (local, remote, localTomb, remoteTomb) {

        case (let l?, let r?, _, _):
            if winner(r, l) == .remote {
                syncLog(
                    .folder, "Folder \(id) [\(l.name)]: remote newer (v\(r.version) vs local v\(l.version)) → update")
                applyFolderRecord(r, to: l, localCoverByHash: localCoverByHash)
            } else if winner(r, l) == .local {
                syncLog(
                    .folder, "Folder \(id) [\(l.name)]: local newer (v\(l.version) vs remote v\(r.version)) → stays")
            }
            // Asked for whenever a record names it: this sync brought it, or an earlier one ended without the file.
            awaitCover(of: l, from: deviceID, recordHash: r.coverHash)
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
                if !l.hasImportedBook {
                    if isInUse(l, notes: notes) {
                        l.outranksWhenEdited(rt.version)
                        heldFolders.insert(id)
                    } else {
                        deleteFolder(l, deletedBy: remoteManifest, context: context)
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
                    r, context: context, localFolderMap: &localFolderMap, localCoverByHash: localCoverByHash)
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
                r, context: context, localFolderMap: &localFolderMap, localCoverByHash: localCoverByHash)
            awaitCover(of: folder, from: deviceID, recordHash: r.coverHash)

        case (_?, nil, _, nil), (nil, nil, _, _):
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
        DeletionService.remove(folder, in: context, tombstones: false, discard: discardAfterSave)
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

    private static func awaitCover(of folder: Folder, from deviceID: UUID, recordHash: String?) {
        guard let hash = folder.awaitedCoverHash, hash == recordHash else { return }
        pendingFolderCovers[folder.id] = PendingCover(deviceID: deviceID, hash: hash)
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
        notes: [UUID: [UUID]],
        localFolderMap: [UUID: Folder],
        from deviceID: UUID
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
                    r, existing: l, localFolderMap: localFolderMap, deviceID: deviceID)
            } else if winner(r, l) == .local {
                syncLog(.entry, "Entry \(id) [\(l.title)]: local newer (v\(l.version) vs remote v\(r.version)) → stays")
                l.mergeDeletedRecordings(r.deletedRecordings)
            }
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
                if isInUse(l, notes: notes) {
                    l.outranksWhenEdited(rt.version)
                } else {
                    DeletionService.remove(l, in: context, tombstone: false, discard: discardAfterSave)
                }
            } else {
                syncLog(
                    .entry,
                    "Entry \(id) [\(l.title)]: local v\(l.version) > remote tombstone v\(rt.version) → stays"
                )
            }

        case (nil, let r?, let lt?, _):
            if r.version > lt.version {
                syncLog(
                    .entry,
                    "Entry \(id) [\(r.title)]: remote v\(r.version) > local tombstone v\(lt.version) → stage insert (resurrect)"
                )
                stageInsert(r, deviceID: deviceID)
            } else {
                syncLog(
                    .skipped,
                    "Entry \(id) [\(r.title)]: SKIPPED — local tombstone v\(lt.version) ≥ remote v\(r.version)")
            }

        case (nil, let r?, nil, _):
            syncLog(.entry, "Entry \(id) [\(r.title)]: new remote → stage insert")
            stageInsert(r, deviceID: deviceID)

        case (_?, nil, _, nil), (nil, nil, _, _):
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
    private static func requestMissingAudio(_ r: SyncManifest.EntryRecord, for l: Entry, deviceID: UUID) {
        guard l.localAudioState == .missing, let hash = l.audioHash, r.audioHash == hash,
            pendingEntryResources[l.id] == nil
        else { return }
        syncLog(.entry, "Entry \(l.id) [\(l.title)]: audio file missing here, peer names the same audio → expect it")
        setPending(
            PendingEntry(
                record: r, deviceID: deviceID, isInsert: false, needsBody: false, needsAudio: true, needsTokens: false,
                audioOnly: true))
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
        _ r: SyncManifest.EntryRecord, existing l: Entry, localFolderMap: [UUID: Folder], deviceID: UUID
    ) {
        // A document entry has no body to send. A chapter whose document differs gets the peer's.
        // Imported content is immutable and travels by hash: a chapter with a document of another hash keeps its own.
        let keepsDocument = r.contentKind == .document && l.documentHash != nil && r.documentHash != l.documentHash
        if keepsDocument {
            syncLog(.skipped, "Entry \(l.id) [\(l.title)]: the peer's document differs — kept as it is")
        }
        let needsDocument = r.contentKind == .document && r.documentHash != nil && l.documentHash == nil
        let needsBody = r.contentKind != .document && l.bodyHash != r.bodyHash
        // A text edit drops generated audio (`AudioLibrary.changeText`), also when a later one brought the text back to
        // what it is here. Nothing is waited for: there is no audio to come.
        let removesAudio = r.audioHash == nil && l.audioHash != nil
        // Only audio that replaces a file here holds back the rest of the record. Missing audio is asked for by
        // `awaitMissingAudio`, and freed audio, also when the peer's hash changed, only when the user asks (decision 19).
        let needsAudio = !removesAudio && l.localAudioState == .available && l.audioHash != r.audioHash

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
                if removesAudio { AudioLibrary.removeAudio(from: l, discard: discardAfterSave) }
                adoptTimingsIdentity(of: r, in: l)
                applyEntryMetadata(r, to: l, folder: r.folderId.flatMap { localFolderMap[$0] })
            case .stays:
                applyEntryMetadata(r, to: l, folder: r.folderId.flatMap { localFolderMap[$0] }, keepsAudio: true)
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
                deviceID: deviceID,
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

    /// The entry comes with its audio missing: audio can arrive much later than the text, and is then asked for by
    /// `awaitMissingAudio`.
    private static func stageInsert(_ r: SyncManifest.EntryRecord, deviceID: UUID) {
        setPending(
            PendingEntry(
                record: r,
                deviceID: deviceID,
                isInsert: true,
                needsBody: r.contentKind != .document,
                needsAudio: false,
                needsTokens: r.tokensHash.map { $0 != FileHashing.emptyHash } ?? (r.audioHash != nil),
                needsDocument: r.contentKind == .document
            ))
    }

    /// - Parameter keepsAudio: a recording here stays: the record's audio is not taken.
    private static func applyEntryMetadata(
        _ r: SyncManifest.EntryRecord, to l: Entry, folder: Folder?, keepsAudio: Bool = false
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
        l.folder = folder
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
        localEntryMap: [UUID: Entry], context: ModelContext
    ) -> UUID? {
        switch (local, remote, localTomb, remoteTomb) {

        case (let l?, let r?, _, _):
            if winner(r, l) == .remote {
                syncLog(.note, "Note \(id): remote newer (v\(r.version) vs local v\(l.version)) → update")
                applyNoteRecord(r, to: l)
                return r.entryId
            }
            takePlace(of: r, for: l, in: localEntryMap[l.entryId])

        case (let l?, nil, _, let rt?):
            if rt.version >= l.version {
                if ItemsInUse.shared.holdBack([id]) {
                    l.outranksWhenEdited(rt.version)
                    return nil
                }
                syncLog(.deleted, "Note \(id): remote tombstone v\(rt.version) ≥ local v\(l.version) → delete")
                DeletionService.remove(l, in: context, tombstone: false)
            }

        case (nil, let r?, let lt?, _):
            if r.version > lt.version {
                syncLog(.note, "Note \(id): remote v\(r.version) > local tombstone v\(lt.version) → insert (resurrect)")
                // Drop the tombstone only if the note really comes back; otherwise the deletion is kept.
                if insertNote(r, entry: localEntryMap[r.entryId], context: context) {
                    context.delete(lt)
                    return r.entryId
                }
            } else {
                syncLog(.skipped, "Note \(id): SKIPPED — local tombstone v\(lt.version) ≥ remote v\(r.version)")
            }

        case (nil, let r?, nil, _):
            if insertNote(r, entry: localEntryMap[r.entryId], context: context) {
                return r.entryId
            }

        case (_?, nil, _, nil), (nil, nil, _, _):
            break
        }
        return nil
    }

    /// The same note, placed by the peer in the very text this device has now, while the place here was made in another:
    /// the peer's is exact. The place has no version of its own (`NoteAnchoring`).
    private static func takePlace(of r: SyncManifest.NoteRecord, for l: Note, in entry: Entry?) {
        guard winner(r, l) == .neither,
            let identity = TextIdentity(version: r.projectionVersion, hash: r.renderedTextHash),
            identity != l.textIdentity, entry?.textIdentity == identity
        else { return }
        l.rangeLocation = r.rangeLocation
        l.rangeLength = r.rangeLength
        l.projectionVersion = r.projectionVersion
        l.renderedTextHash = r.renderedTextHash
    }

    /// Inserts a remote note only if its entry exists locally. Notes of entries arriving in this sync
    /// are deferred (`PendingEntry.notes`); anything else would be an orphan (entry deleted here,
    /// or its tombstone already vacuumed). An entry deleted earlier in this same merge counts as gone.
    private static func insertNote(
        _ r: SyncManifest.NoteRecord, entry: Entry?, context: ModelContext
    ) -> Bool {
        guard let entry, !entry.isDeleted else {
            syncLog(.skipped, "Note \(r.id): SKIPPED — its entry \(r.entryId) doesn't exist locally")
            return false
        }
        context.insert(makeNote(r))
        return true
    }

    private static func makeNote(_ r: SyncManifest.NoteRecord) -> Note {
        syncLog(.note, "Note \(r.id): new remote → insert")
        let note = Note(
            id: r.id, entryId: r.entryId, quote: r.quote, comment: r.comment,
            range: NSRange(location: r.rangeLocation, length: r.rangeLength),
            createdAt: r.createdAt, updatedAt: r.updatedAt)
        note.projectionVersion = r.projectionVersion
        note.renderedTextHash = r.renderedTextHash
        note.version = r.version
        note.observedVersion = max(r.observedVersion, r.version)
        return note
    }

    /// Notes deferred until their entry is applied, with what the library has of them. Read before anything changes, so
    /// that a failed read changes nothing.
    private struct DeferredNotes {
        let records: [SyncManifest.NoteRecord]
        let notes: [UUID: Note]
        let tombstones: [UUID: Tombstone]
    }

    private static func deferredNotes(
        _ records: [SyncManifest.NoteRecord], context: ModelContext
    ) throws -> DeferredNotes {
        guard !records.isEmpty else { return DeferredNotes(records: [], notes: [:], tombstones: [:]) }
        let ids = records.map(\.id)
        let notes = try read(FetchDescriptor<Note>(predicate: #Predicate { ids.contains($0.id) }), context)
        let tombstones = try read(FetchDescriptor<Tombstone>(predicate: #Predicate { ids.contains($0.id) }), context)
        return DeferredNotes(
            records: records,
            notes: Dictionary(
                notes.filter { !$0.isDeleted }.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first }),
            tombstones: Dictionary(tombstones.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first }))
    }

    /// Applies deferred notes, with the same rules as `processNoteDiff`. Their entries are in the context now.
    private static func apply(_ deferred: DeferredNotes, to entries: [Entry], context: ModelContext) {
        let entries = Dictionary(entries.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for r in deferred.records {
            if let l = deferred.notes[r.id] {
                if winner(r, l) == .remote { applyNoteRecord(r, to: l) }
                takePlace(of: r, for: l, in: entries[l.entryId])
            } else if let lt = deferred.tombstones[r.id], r.version <= lt.version {
                syncLog(.skipped, "Note \(r.id): SKIPPED — local tombstone v\(lt.version) ≥ remote v\(r.version)")
            } else {
                if let lt = deferred.tombstones[r.id] { context.delete(lt) }
                context.insert(makeNote(r))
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

    // MARK: - Receive resources

    /// - Parameter hash: the SHA-256 of the file, worked out by who received it, off the main actor. Here it is only
    ///   compared with the one the record names.
    static func handleReceivedResource(
        name: String,
        at tempURL: URL,
        hash: String,
        from deviceID: UUID,
        context: ModelContext
    ) {
        let fm = FileManager.default
        let parts = name.split(separator: ":", maxSplits: 1).map(String.init)
        guard parts.count == 2 else { return }
        let type = parts[0]
        let idStr = parts[1]
        syncLog(.received, "SyncEngine: Received resource \(type) for ID \(idStr) from \(deviceID)")

        switch type {
        case "body":
            guard let entryId = UUID(uuidString: idStr) else { return }
            let data = try? Data(contentsOf: tempURL)
            try? fm.removeItem(at: tempURL)
            guard let pending = pendingEntryResources[entryId], pending.needsBody else { return }
            // The peer's text can change after it sent its manifest: this is then not the text the record describes.
            guard let text = data.flatMap({ String(data: $0, encoding: .utf8) }),
                pending.record.bodyHash.map({ $0 == hash }) ?? true
            else {
                syncLog(.rejected, "SyncEngine: text of \(entryId) is not the one its record names — discarded")
                discardPending(entryId: entryId)
                return
            }
            pendingEntryResources[entryId]?.bodyReceived = true
            pendingEntryResources[entryId]?.bodyText = text
            flushIfComplete(entryId: entryId, context: context)

        case "audio":
            guard let entryId = UUID(uuidString: idStr) else {
                try? fm.removeItem(at: tempURL)
                return
            }
            // Accept audio only for an entry we requested; otherwise a peer could overwrite any local file.
            guard pendingEntryResources[entryId]?.needsAudio == true else {
                syncLog(.rejected, "Unrequested audio for \(entryId) from \(deviceID) — discarded")
                try? fm.removeItem(at: tempURL)
                return
            }
            // Stage the file where it was received; the destination file is only touched in flushIfComplete.
            if let previous = pendingEntryResources[entryId]?.audioLocalURL, previous != tempURL {
                try? fm.removeItem(at: previous)
            }
            pendingEntryResources[entryId]?.audioReceived = true
            pendingEntryResources[entryId]?.audioLocalURL = tempURL
            pendingEntryResources[entryId]?.receivedAudioHash = hash
            flushIfComplete(entryId: entryId, context: context)

        case "tokens":
            guard let entryId = UUID(uuidString: idStr) else { return }
            defer { try? fm.removeItem(at: tempURL) }
            guard let pending = pendingEntryResources[entryId], pending.needsTokens else { return }
            guard let tokensData = try? Data(contentsOf: tempURL),
                pending.record.tokensHash.map({ $0 == hash }) ?? true
            else {
                discardPending(entryId: entryId)
                return
            }
            pendingEntryResources[entryId]?.tokensReceived = true
            pendingEntryResources[entryId]?.tokensData = tokensData.isEmpty ? nil : tokensData
            flushIfComplete(entryId: entryId, context: context)

        case "doc":
            guard let entryId = UUID(uuidString: idStr) else {
                try? fm.removeItem(at: tempURL)
                return
            }
            receiveDocument(entryId: entryId, at: tempURL, hash: hash, from: deviceID, context: context)

        case "bookdata", "bookres":
            receiveBookFile(
                type: type, id: idStr, at: tempURL, hash: hash, from: deviceID, context: context)

        case "cover":
            guard let folderId = UUID(uuidString: idStr) else { return }
            applyCover(
                folderId: folderId, tempURL: tempURL, hash: hash, context: context)

        default:
            try? fm.removeItem(at: tempURL)
        }
    }

    /// There is no file for something this device may be waiting for. Stops waiting and keeps what is here; the next sync
    /// asks again. Only a resource still waited for counts: returns whether one was.
    /// - Parameter mayCome: it exists and could not be had now, so audio here is not given up for it.
    @discardableResult
    static func resourceUnavailable(
        _ name: String, from deviceID: UUID, context: ModelContext, mayCome: Bool = false
    ) -> Bool {
        let target = name.split(separator: ":", maxSplits: 1).map(String.init)
        // A book that cannot be had whole is not taken at all; the next sync asks again.
        if target.count == 2, ["bookdata", "bookres", "doc"].contains(target[0]),
            dropBookWaitingFor(target[0], target[1], peer: deviceID)
        {
            return false
        }
        guard target.count == 2, let id = UUID(uuidString: target[1]) else { return false }
        // Only from the peer supplying it: another peer may be sending the same resource.
        if target[0] == "audio", let pending = pendingEntryResources[id], pending.deviceID == deviceID,
            pending.needsAudio, !pending.audioReceived
        {
            if !pending.audioOnly, !pending.record.audioIsShared, !mayCome {
                // Nobody has published this audio, and it may never come: the entry's other changes do not wait.
                syncLog(.warning, "SyncEngine: the audio of \(id) is not shared — taken without it")
                pendingEntryResources[id]?.needsAudio = false
                pendingEntryResources[id]?.removesAudio = true
                flushIfComplete(entryId: id, context: context)
            } else {
                syncLog(.warning, "SyncEngine: \(deviceID) has no audio for \(id) — entry left as it is")
                discardPending(entryId: id)
            }
        } else if ["body", "tokens"].contains(target[0]), let pending = pendingEntryResources[id],
            pending.deviceID == deviceID
        {
            syncLog(.warning, "SyncEngine: no \(target[0]) for \(id) — entry left as it is")
            discardPending(entryId: id)
        } else if target[0] == "cover", pendingFolderCovers[id]?.deviceID == deviceID {
            // The folder remembers which cover it lacks (`awaitedCoverHash`), so the next sync asks again.
            syncLog(.warning, "SyncEngine: \(deviceID) has no cover for folder \(id) — cover left as it is")
            pendingFolderCovers.removeValue(forKey: id)
        } else {
            return false
        }
        return true
    }

    /// Named by the entry and the whole hash, so that received audio never lands on other audio. Resource names carry the
    /// entry ID only, so the container is told from the file's header.
    static func audioDestination(for file: URL, id: UUID, hash: String, in directory: URL) throws -> URL {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        let isCAF = try handle.read(upToCount: 4) == Data("caff".utf8)
        return directory.appending(path: "\(id.uuidString)-\(hash).\(isCAF ? "caf" : "m4a")")
    }

    /// Moves received audio, already checked against its hash, into the library. A file that is there has the same name and
    /// so the same contents: a run whose save failed left it, and this one takes it over.
    private static func keepReceived(_ file: URL, as destination: URL) throws {
        let fm = FileManager.default
        if fm.fileExists(atPath: destination.path) {
            _ = try fm.replaceItemAt(destination, withItemAt: file)
        } else {
            try fm.moveItem(at: file, to: destination)
        }
        session.replacedFiles.removeAll { $0.lastPathComponent == destination.lastPathComponent }
    }

    /// At launch, before any sync: removes received audio that no entry names, left by a run whose save failed before the
    /// app ended. Only files with the names `audioDestination` gives. Nothing is removed when the library cannot be read.
    static func sweepUnnamedAudio(in context: ModelContext, directory: URL = .documentsDirectory) {
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        let received = files.filter {
            $0.lastPathComponent.wholeMatch(of: /[0-9A-F]{8}(-[0-9A-F]{4}){3}-[0-9A-F]{12}-[0-9a-f]{64}\.(m4a|caf)/)
                != nil
        }
        guard !received.isEmpty else { return }
        var descriptor = FetchDescriptor<Entry>()
        descriptor.propertiesToFetch = [\.audioFileURL]
        guard let entries = try? context.fetch(descriptor) else { return }
        let named = Set(entries.compactMap { $0.audioFileURL?.lastPathComponent })
        for file in received where !named.contains(file.lastPathComponent) {
            syncLog(.deleted, "SyncEngine: removing \(file.lastPathComponent), which no entry names")
            try? FileManager.default.removeItem(at: file)
        }
    }

    // MARK: - Atomic apply for entries

    /// The file of audio missing here has arrived. It is taken only if it is the audio this entry names (its hash is
    /// checked) and the entry still lacks it; nothing else of the entry changes, and no version moves.
    private static func installFetchedAudio(_ pending: PendingEntry, for entry: Entry?, context: ModelContext) {
        guard let entry, entry.localAudioState == .missing, let hash = entry.audioHash,
            hash == pending.record.audioHash, let file = pending.audioLocalURL,
            let tokens = entry.tokens, entry.timingsAreCurrent,
            pending.receivedAudioHash == hash
        else {
            syncLog(.rejected, "SyncEngine: fetched audio for \(pending.record.id) is not the audio wanted — discarded")
            return
        }
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        do {
            try AudioLibrary.requireUsable(tokens, identity: entry.textIdentity, for: .init(entry.projection))
            let destination = try audioDestination(for: file, id: entry.id, hash: hash, in: docs)
            try keepReceived(file, as: destination)
            try AudioLibrary.install(
                destination, as: destination, in: entry, tokens: tokens,
                timingsIdentity: entry.textIdentity, hash: hash, discard: discardAfterSave, update: { _ in },
                commit: { try save(context) })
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

    private static func flushIfComplete(entryId: UUID, context: ModelContext) {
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
        // Everything the entry is applied to is read here, before anything changes.
        let existingEntry: Entry?
        let folder: Folder?
        let tombstones: [Tombstone]
        let notes: DeferredNotes
        do {
            existingEntry = try self.entry(entryId, context)
            folder = try r.folderId.flatMap { try self.folder($0, context) }
            tombstones = try read(FetchDescriptor<Tombstone>(predicate: #Predicate { $0.id == entryId }), context)
            notes = try deferredNotes(pending.notes, context: context)
        } catch {
            noteFailedRead(error, of: entryId)
            discardPending(entryId: entryId)
            return
        }
        guard pending.isInsert == (existingEntry == nil) else {
            discardPending(entryId: entryId)
            return
        }

        if pending.audioOnly {
            installFetchedAudio(pending, for: existingEntry, context: context)
            discardPending(entryId: entryId)
            return
        }

        // The user can have edited the entry while its resources were on their way: that edit is newer now.
        if let existingEntry, winner(r, existingEntry) != .remote {
            syncLog(.skipped, "SyncEngine: Entry \(entryId) changed here meanwhile — left as it is")
            discardPending(entryId: entryId)
            return
        }

        var documentData: Data?
        if pending.needsDocument {
            guard let file = pending.documentFile, let data = try? Data(contentsOf: file) else {
                discardPending(entryId: entryId)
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
                return
            }
        }

        // All-or-nothing: audio is installed before the DB is touched. If that fails, leave the entry
        // (and its version) untouched so the next merge sees "remote newer"/"new remote" and retries.
        var staged: (file: URL, destination: URL, hash: String)?
        if pending.needsAudio, keptTimings == nil {
            guard let file = pending.audioLocalURL else {
                discardPending(entryId: entryId)
                return
            }
            // The peer's audio can change after it sent its manifest: its timings would then belong to other audio.
            guard let hash = r.audioHash, pending.receivedAudioHash == hash else {
                syncLog(.rejected, "SyncEngine: audio of \(entryId) is not the one its record names — discarded")
                discardPending(entryId: entryId)
                return
            }
            do {
                staged = (file, try audioDestination(for: file, id: entryId, hash: hash, in: docs), hash)
            } catch {
                syncLog(.error, "SyncEngine: Cannot read received audio: \(error)")
                discardPending(entryId: entryId)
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
                for tombstone in tombstones { context.delete(tombstone) }

                entry.folder = folder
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
                Self.apply(notes, to: [entry], context: context)
                NoteAnchoring.reanchorNotes(of: entry, in: context)
            }
        } else {
            guard let existingEntry else { return }
            entry = existingEntry
            apply = { entry in
                // First, while the entry still describes the audio being removed.
                if keptTimings != nil {
                    syncLog(.entry, "SyncEngine: Entry \(entryId): the recording here stays, with the peer's text")
                    entry.keepPlaceAsText()
                } else if pending.removesAudio {
                    syncLog(
                        .audioDropped,
                        "SyncEngine: Entry \(entryId): peer's text edit dropped its audio — removing ours")
                    AudioLibrary.removeAudio(from: entry, discard: discardAfterSave)
                }
                applyEntryMetadata(r, to: entry, folder: folder, keepsAudio: keptTimings != nil)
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
                Self.apply(notes, to: [entry], context: context)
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
                try keepReceived(staged.file, as: staged.destination)
                try AudioLibrary.install(
                    staged.destination, as: staged.destination, in: entry, tokens: tokens,
                    timingsIdentity: timingsIdentity,
                    text: text, hash: staged.hash, discard: discardAfterSave, update: apply)
            } catch {
                syncLog(.error, "SyncEngine: Failed to install audio for \(entryId): \(error)")
                noteFailure(error)
                syncLog(.warning, "SyncEngine: Entry \(entryId) skipped — will retry on next sync")
                discardPending(entryId: entryId)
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
            if takeReadingPlace(of: folder, place) { saveOrNote(context) }
        }
        discardPending(entryId: entryId)
    }

    private static func applyCover(
        folderId: UUID, tempURL: URL, hash: String, context: ModelContext
    ) {
        let fm = FileManager.default
        let docs = fm.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let coversDir = docs.appendingPathComponent("Covers")
        try? fm.createDirectory(at: coversDir, withIntermediateDirectories: true)

        let found: Folder?
        do {
            found = try self.folder(folderId, context)
        } catch {
            // The folder remembers which cover it lacks, so the next sync asks again.
            noteFailedRead(error, of: folderId)
            try? fm.removeItem(at: tempURL)
            pendingFolderCovers.removeValue(forKey: folderId)
            return
        }
        guard let folder = found else {
            // The cover of a book arriving whole may come before the book: keep it for when the book is in.
            if pendingBooks[folderId] != nil {
                if let previous = pendingBooks[folderId]?.coverFile, previous.url != tempURL {
                    try? fm.removeItem(at: previous.url)
                }
                pendingBooks[folderId]?.coverFile = (tempURL, hash)
                return
            }
            try? fm.removeItem(at: tempURL)
            pendingFolderCovers.removeValue(forKey: folderId)
            return
        }

        defer {
            try? fm.removeItem(at: tempURL)
            pendingFolderCovers.removeValue(forKey: folderId)
        }
        // The folder can have taken another cover since: the user's, or a later record's.
        guard folder.awaitedCoverHash == hash else {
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
}

extension Versionable {
    /// The item was deleted elsewhere and stays while it is open here: an edit made now is newer than that deletion.
    fileprivate func outranksWhenEdited(_ tombstone: Int64) { observedVersion = max(observedVersion, tombstone) }
}
