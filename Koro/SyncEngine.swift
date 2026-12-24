import BookImport
import Foundation
import KoroLibrary
import SwiftData

/// Merges what other devices published into the library, for one sync: see "Merge rules" in docs/icloud-sync.md. In the
/// comments here such a device is the peer.
///
/// `merge` takes a manifest, `needs` says what it waits for, and each of those is answered with `receive`, or `goWithout`
/// when it cannot be had. These throw only when the library here cannot be read or saved, which ends the sync. What is
/// wrong with something that arrived holds back its own record, or its whole book, and the next sync asks again.
///
/// What each kind of record does is in `Sync/MergeFolders`, `MergeBooks`, `MergeEntries`, `MergeArrivedEntries` and
/// `MergeNotes`.
@MainActor
final class SyncEngine {

    /// Tests make them throw.
    struct Hooks {
        /// Called before the library is read.
        var willRead: (@MainActor () throws -> Void)?
        /// Called before the library is saved.
        var willSave: (@MainActor () throws -> Void)?
    }

    let context: ModelContext
    /// Where books' files live.
    let bookStorage: BookStorage
    /// What screens show, which a merge does not delete.
    let itemsInUse: ItemsInUse
    private let hooks: Hooks

    /// Staged incoming entries — DB is NOT mutated until `isComplete`.
    var pendingEntries: [UUID: PendingEntry] = [:]
    /// Covers awaited, by folder.
    var pendingCovers: [UUID: PendingCover] = [:]
    /// A book's reading place whose chapter is staged by this sync, by the folder's id: it is merged once the entry
    /// is applied, with the text identity the entry then has.
    var pendingReadingPlaces: [UUID: BookReadingPlace] = [:]
    /// Books arriving whole, by the folder's id: nothing of one is in the library until all of it has been received
    /// and verified.
    var pendingBooks: [UUID: PendingBook] = [:]
    /// Files the library names no more, deleted once that is saved: until then the store still has the old names. After an
    /// error they stay.
    var replacedFiles: [URL] = []

    /// Who makes it ends it with `discardAll`.
    init(
        context: ModelContext, books: BookStorage = BookStorage(), itemsInUse: ItemsInUse = ItemsInUse(),
        hooks: Hooks = Hooks()
    ) {
        self.context = context
        bookStorage = books
        self.itemsInUse = itemsInUse
        self.hooks = hooks
    }

    // MARK: - Main merge entry point

    /// Merges the manifest another device published in the sync folder.
    func merge(published remote: SyncManifest, by deviceID: UUID) throws {
        let interval = BooksPerf.begin("sync.merge")
        defer { interval.end("\(remote.entries.count) entries") }
        do {
            syncLog(.merge, "SyncEngine: Starting merge with device \(deviceID)")
            try mergeManifest(remote, from: deviceID)
        } catch {
            discard(from: deviceID)
            throw error
        }
    }

    /// Whether `error` is about what arrived, not about the library here: it then holds back its own record only.
    static func isAboutWhatArrived(_ error: any Error) -> Bool {
        error is BookSyncError || error is DecodingError || error is AudioLibrary.UnusableTimings
    }

    /// A failed read is never taken for "no such record": what depends on it is held back, for the next sync.
    func read<T>(_ descriptor: FetchDescriptor<T>, in other: ModelContext? = nil) throws -> [T] {
        try hooks.willRead?()
        return try (other ?? context).fetch(descriptor)
    }

    func entry(_ id: UUID) throws -> Entry? {
        try read(FetchDescriptor<Entry>(predicate: #Predicate { $0.id == id })).first { !$0.isDeleted }
    }

    func folder(_ id: UUID) throws -> Folder? {
        try read(FetchDescriptor<Folder>(predicate: #Predicate { $0.id == id })).first { !$0.isDeleted }
    }

    func save(_ other: ModelContext? = nil) throws {
        try hooks.willSave?()
        try OwnSave.perform { try (other ?? context).save() }
        for file in replacedFiles { try? FileManager.default.removeItem(at: file) }
        replacedFiles = []
    }

    func discardAfterSave(_ file: URL) { replacedFiles.append(file) }

    func discardCoverAfterSave(_ name: String?) {
        if let file = CoverImageManager.shared.getURL(for: name) { discardAfterSave(file) }
    }

    /// Something a record needs that travels as an object of its own.
    nonisolated enum Resource: Hashable, CustomStringConvertible {
        /// Of entries.
        case text(UUID)
        case document(UUID)
        case timings(UUID)
        case audio(UUID)
        /// Of folders.
        case cover(UUID)
        case bookData(UUID)
        case bookFile(UUID, hash: String)

        var isAudio: Bool {
            if case .audio = self { return true }
            return false
        }

        var description: String {
            switch self {
            case .text(let id): "text:\(id)"
            case .document(let id): "document:\(id)"
            case .timings(let id): "timings:\(id)"
            case .audio(let id): "audio:\(id)"
            case .cover(let id): "cover:\(id)"
            case .bookData(let id): "bookData:\(id)"
            case .bookFile(let id, let hash): "bookFile:\(id):\(hash)"
            }
        }
    }

    struct Need: Hashable {
        let resource: Resource
        /// The object that is the resource.
        let hash: String
        /// False for audio that was not in the folder when its record was published: nobody may ever put it there.
        var isShared = true
    }

    /// What the merge of the device's manifest still waits for: texts and books first, audio last.
    func needs(from deviceID: UUID) -> [Need] {
        var needs: [Need] = []
        var audio: [Need] = []
        func add(_ resource: Resource, _ hash: String?) {
            if let hash { needs.append(Need(resource: resource, hash: hash)) }
        }
        for (id, book) in pendingBooks where book.deviceID == deviceID {
            if book.payload == nil { add(.bookData(id), book.record.bookDataHash) }
            for chapter in book.chapters where book.documents[chapter.id] == nil {
                add(.document(chapter.id), chapter.documentHash)
            }
            for hash in book.requiredResources where book.resources[hash] == nil {
                add(.bookFile(id, hash: hash), hash)
            }
        }
        for (id, entry) in pendingEntries where entry.deviceID == deviceID {
            if entry.needsBody, !entry.bodyReceived { add(.text(id), entry.record.bodyHash) }
            if entry.needsDocument, !entry.documentReceived { add(.document(id), entry.record.documentHash) }
            if entry.needsTokens, !entry.tokensReceived { add(.timings(id), entry.record.tokensHash) }
            if entry.needsAudio, !entry.audioReceived, let hash = entry.record.audioHash {
                audio.append(
                    Need(resource: .audio(id), hash: hash, isShared: entry.record.audioIsShared))
            }
        }
        for (id, cover) in pendingCovers where cover.deviceID == deviceID && pendingBooks[id]?.coverFile == nil {
            add(.cover(id), cover.hash)
        }
        func ordered(_ needs: [Need]) -> [Need] {
            needs.sorted { $0.resource.description < $1.resource.description }
        }
        return ordered(needs) + ordered(audio)
    }

    /// Waits for the files of audio that is missing here and that the manifest names too.
    func awaitMissingAudio(in remote: SyncManifest, from deviceID: UUID) throws {
        let entries = Dictionary(
            try context.fetch(FetchDescriptor<Entry>()).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for record in remote.entries {
            if let entry = entries[record.id] { requestMissingAudio(record, for: entry, deviceID: deviceID) }
        }
    }

    /// Drops what the merge of the device's manifest still waits for. The next merge asks for it again.
    func discard(from deviceID: UUID) {
        for (id, book) in pendingBooks where book.deviceID == deviceID {
            syncLog(.warning, "SyncEngine: book \(id) is not complete — left for the next sync")
            discardPendingBook(id)
        }
        for (id, entry) in pendingEntries where entry.deviceID == deviceID { discardPending(entryId: id) }
        for (id, cover) in pendingCovers where cover.deviceID == deviceID {
            pendingCovers.removeValue(forKey: id)
        }
    }

    /// - Throws: when the library cannot be read, before anything changes but the books deleted first, or cannot be saved.
    ///   A library that cannot be read must never be taken for an empty one.
    private func mergeManifest(
        _ remote: SyncManifest, from deviceID: UUID
    ) throws {
        let notes = noteIDs(try read(FetchDescriptor<Note>()))
        _ = try read(FetchDescriptor<Entry>())
        _ = try read(FetchDescriptor<Tombstone>())
        // A book the peer deleted goes first, with nothing else pending in the context (see `DeletionService`).
        let keptBooks = try deleteBooksDeleted(by: remote, notes: notes)
        // Every read of the merge is here: one that failed later would leave a part of the merge in the context.
        let localFolders = try read(FetchDescriptor<Folder>())
        let localEntries = try read(FetchDescriptor<Entry>())
        let localTombstones = try read(FetchDescriptor<Tombstone>())
        let allNotes = try read(FetchDescriptor<Note>())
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
                notes: localNoteIDs,
                localFolderMap: localFolderMap,
                from: deviceID
            )
        }

        // A book's reading place — after entries, so that its chapter and the chapter's text identity are the ones
        // this sync brings. Folders inserted here take it too.
        for record in remote.folders {
            guard let folder = localFolderMap[record.id], !folder.isDeleted else { continue }
            if let place = record.readingPlace, pendingEntries[place.entryID] != nil {
                pendingReadingPlaces[folder.id] = place
            } else {
                pendingReadingPlaces.removeValue(forKey: folder.id)
                takeReadingPlace(of: folder, record.readingPlace)
            }
        }

        // Notes — after entries, so entry deletions (and the notes they take along) have happened
        // and resurrected entries are already staged in pendingEntries.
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
            if let r = remoteNoteMap[id], let p = pendingEntries[r.entryId], p.isInsert || p.needsBody {
                syncLog(.note, "Note \(id): deferred until entry \(r.entryId) is flushed")
                pendingEntries[r.entryId]?.notes.append(r)
                continue
            }
            if let entryId = processNoteDiff(
                id: id,
                local: localNoteMap[id], remote: remoteNoteMap[id],
                localTomb: localTombstoneMap[id], remoteTomb: remoteTombstoneMap[id],
                localEntryMap: localEntryMap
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
            } else if pendingEntries[rt.id] == nil {
                // Don't import a tombstone for an id we're currently staging as a resurrection
                syncLog(.tombstone, "SyncEngine: Importing tombstone \(rt.entityType) \(rt.id) v\(rt.version)")
                let t = Tombstone(id: rt.id, entityType: rt.entityType, deletedAt: rt.deletedAt, version: rt.version)
                context.insert(t)
            }
        }

        try save()
        syncLog(
            .summary,
            "SyncEngine: Merge done. pendingEntries=\(pendingEntries.count) pendingBooks=\(pendingBooks.count) pendingCovers=\(pendingCovers.count)"
        )
    }

    /// Drops everything staged or counted by any sync, with the files received for it. For erasing the library:
    /// nothing of an earlier sync is applied afterwards.
    func discardAll() {
        for id in Array(pendingBooks.keys) { discardPendingBook(id) }
        for id in Array(pendingEntries.keys) { discardPending(entryId: id) }
        pendingCovers.removeAll()
        pendingReadingPlaces.removeAll()
    }

    func discardUnrequested(_ file: URL, _ resource: Resource) {
        syncLog(.rejected, "Unrequested \(resource) — discarded")
        try? FileManager.default.removeItem(at: file)
    }

    private func noteIDs(_ notes: [Note]) -> [UUID: [UUID]] {
        Dictionary(grouping: notes, by: \.entryId).mapValues { $0.map(\.id) }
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
    // records' side is `LibraryRecord.compared`.

    static func winner(_ r: SyncManifest.FolderItem, _ l: Folder) -> Winner {
        Self.winner(remote: (r.version, r.updatedAt), local: (l.version, l.updatedAt)) {
            (
                r.compared,
                [l.name, l.iconName, "\(l.sortOrder)", l.kind.rawValue, l.language ?? "", l.folderDescription ?? ""]
            )
        }
    }

    static func winner(_ r: SyncManifest.EntryItem, _ l: Entry) -> Winner {
        Self.winner(remote: (r.version, r.updatedAt), local: (l.version, l.updatedAt)) {
            (
                r.compared,
                [l.title, "\(l.sortOrder)", l.folder?.id.uuidString ?? "", l.bodyHash ?? ""]
            )
        }
    }

    static func winner(_ r: NoteRecord, _ l: Note) -> Winner {
        Self.winner(remote: (r.version, r.updatedAt), local: (l.version, l.updatedAt)) {
            (r.compared, [l.entryId.uuidString, l.quote, l.comment])
        }
    }

    // MARK: - Receive resources

    /// Takes a file that `needs` asked for, and applies what was waiting only for it.
    /// - Parameter hash: the SHA-256 of the file, worked out by who received it, off the main actor. Here it is only
    ///   compared with the one the record names.
    func receive(_ resource: Resource, at file: URL, hash: String, from deviceID: UUID) throws {
        syncLog(.received, "SyncEngine: Received \(resource) from \(deviceID)")
        switch resource {
        case .text(let id): try receiveText(of: id, at: file, hash: hash)
        case .document(let id): try receiveDocument(of: id, at: file, hash: hash, from: deviceID)
        case .timings(let id): try receiveTimings(of: id, at: file, hash: hash)
        case .audio(let id): try receiveAudio(of: id, at: file, hash: hash)
        case .cover(let id): try receiveCover(of: id, at: file, hash: hash)
        case .bookData(let id): try receiveBookData(of: id, at: file, from: deviceID)
        case .bookFile(let id, let name): try receiveBookFile(name, of: id, at: file, hash: hash, from: deviceID)
        }
    }

    /// There is no file for something this device may be waiting for. Stops waiting and keeps what is here; the next sync
    /// asks again. Only from the peer supplying it: another peer may be sending the same resource.
    /// - Parameter mayCome: it exists and could not be had now, so audio here is not given up for it.
    func goWithout(_ resource: Resource, from deviceID: UUID, mayCome: Bool = false) throws {
        switch resource {
        case .bookData(let id), .bookFile(let id, _):
            // A book that cannot be had whole is not taken at all.
            guard pendingBooks[id]?.deviceID == deviceID else { return }
            discardPendingBook(id)
        case .document(let id):
            if let bookID = pendingBook(ofChapter: id, from: deviceID) {
                discardPendingBook(bookID)
            } else if let pending = pendingEntries[id], pending.deviceID == deviceID, pending.needsDocument,
                !pending.documentReceived
            {
                discardPending(entryId: id)
            } else {
                return
            }
        case .text(let id), .timings(let id):
            guard pendingEntries[id]?.deviceID == deviceID else { return }
            discardPending(entryId: id)
        case .audio(let id):
            guard let pending = pendingEntries[id], pending.deviceID == deviceID, pending.needsAudio,
                !pending.audioReceived
            else { return }
            if !pending.audioOnly, !pending.record.audioIsShared, !mayCome {
                // Nobody has published this audio, and it may never come: the entry's other changes do not wait.
                syncLog(.warning, "SyncEngine: the audio of \(id) is not shared — taken without it")
                pendingEntries[id]?.needsAudio = false
                pendingEntries[id]?.removesAudio = true
                return try flushIfComplete(entryId: id)
            }
            discardPending(entryId: id)
        case .cover(let id):
            // The folder remembers which cover it lacks (`awaitedCoverHash`).
            guard pendingCovers[id]?.deviceID == deviceID else { return }
            pendingCovers.removeValue(forKey: id)
        }
        syncLog(.warning, "SyncEngine: \(deviceID) has no \(resource) — what needs it is left as it is")
    }
}

extension Versionable {
    /// The item was deleted elsewhere and stays while it is open here: an edit made now is newer than that deletion.
    func outranksWhenEdited(_ tombstone: Int64) { observedVersion = max(observedVersion, tombstone) }
}
