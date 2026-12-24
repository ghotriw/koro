import Foundation
import KoroLibrary
import SwiftData

/// Imported books: they arrive whole or not at all, and are deleted with their files.
extension SyncEngine {
    /// A book that has not arrived yet. Staged files stay outside the library until the whole book is complete.
    struct PendingBook {
        let record: SyncManifest.FolderItem
        let deviceID: UUID
        /// The book's chapters as the peer's manifest lists them.
        let chapters: [SyncManifest.EntryItem]
        /// Chapters that still wait for audio or word timings: they come in with an older version, so the next
        /// sync asks for what did not arrive.
        let chaptersWithMedia: Set<UUID>
        var notes: [NoteRecord] = []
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

    /// Deletes the books the peer deleted, before anything else in the merge changes the context: a failed save
    /// of a deletion rolls the context back, which must not take other changes with it. Returns the ids of the
    /// books that stay (a screen shows them) and of their chapters, so nothing else of the merge touches them.
    func deleteBooksDeleted(
        by remote: SyncManifest, notes: [UUID: [UUID]]
    ) throws -> Set<UUID> {
        let tombstones = Dictionary(
            remote.tombstones.filter { $0.entityType == "folder" }.map { ($0.id, $0) }, uniquingKeysWith: { $1 })
        let remoteFolders = Set(remote.folders.map(\.id))
        var kept: Set<UUID> = []
        for folder in try read(FetchDescriptor<Folder>()) where folder.hasImportedBook {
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
            try DeletionService.delete(folder, in: context, books: bookStorage, tombstones: theirs)
        }
        return kept
    }

    /// Registers a book that is not here. Its chapters and their documents are the peer's; nothing enters the
    /// library until `applyBook`.
    func stageBook(
        _ r: SyncManifest.FolderItem, in remote: SyncManifest, localCoverByHash: [String: String], deviceID: UUID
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
            pendingCovers[r.id] = PendingCover(deviceID: deviceID, hash: hash)
        }
        syncLog(.folder, "Book \(r.id) [\(r.name)]: staged with \(chapters.count) chapters")
    }

    func discardPendingBook(_ id: UUID) {
        guard let book = pendingBooks.removeValue(forKey: id) else { return }
        for url in book.stagedFiles { try? FileManager.default.removeItem(at: url) }
        for chapter in book.chapters where pendingEntries[chapter.id]?.bookID == id {
            discardPending(entryId: chapter.id)
        }
        pendingCovers.removeValue(forKey: id)
    }

    /// A file of a book, checked against its hash. One that does not match drops the whole book.
    private func dropBook(_ id: UUID, because why: String, with file: URL) {
        syncLog(.rejected, "SyncEngine: book \(id): \(why) — the whole book is dropped")
        try? FileManager.default.removeItem(at: file)
        discardPendingBook(id)
    }

    func receiveBookData(of id: UUID, at file: URL, from deviceID: UUID) throws {
        guard let book = pendingBooks[id], book.deviceID == deviceID, book.payload == nil,
            let hash = book.record.bookDataHash
        else { return discardUnrequested(file, .bookData(id)) }
        guard let data = try? Data(contentsOf: file),
            let payload = try? BookDataPayload.decode(data, expectedHash: hash), payload.resourceHashesAreFileNames
        else { return dropBook(id, because: "its data does not match its hash", with: file) }
        // The contents name a chapter the peer did not list: not a whole book.
        guard payload.chapterIDs.isSubset(of: Set(book.chapters.map(\.id))) else {
            return dropBook(id, because: "its contents name a chapter that is missing", with: file)
        }
        try? FileManager.default.removeItem(at: file)
        pendingBooks[id]?.payload = payload
        try applyBookIfComplete(id)
    }

    func receiveBookFile(
        _ name: String, of id: UUID, at file: URL, hash: String, from deviceID: UUID
    ) throws {
        guard let book = pendingBooks[id], book.deviceID == deviceID, book.requiredResources.contains(name),
            book.resources[name] == nil
        else { return discardUnrequested(file, .bookFile(id, hash: name)) }
        guard hash == name else { return dropBook(id, because: "a resource does not match its hash", with: file) }
        pendingBooks[id]?.resources[name] = file
        try applyBookIfComplete(id)
    }

    /// The book that is arriving with this chapter.
    func pendingBook(ofChapter id: UUID, from deviceID: UUID) -> UUID? {
        pendingBooks.first { $0.value.deviceID == deviceID && $0.value.chapters.contains { $0.id == id } }?.key
    }

    /// A chapter document: a chapter of a book arriving, or an entry that asked for one.
    func receiveDocument(of entryId: UUID, at file: URL, hash: String, from deviceID: UUID) throws {
        if let bookID = pendingBook(ofChapter: entryId, from: deviceID), let book = pendingBooks[bookID],
            book.documents[entryId] == nil
        {
            guard hash == book.chapters.first(where: { $0.id == entryId })?.documentHash else {
                return dropBook(bookID, because: "the document of \(entryId) does not match its hash", with: file)
            }
            pendingBooks[bookID]?.documents[entryId] = file
            return try applyBookIfComplete(bookID)
        }
        guard let pending = pendingEntries[entryId], pending.needsDocument, pending.deviceID == deviceID,
            !pending.documentReceived
        else { return discardUnrequested(file, .document(entryId)) }
        guard hash == pending.record.documentHash else {
            syncLog(.rejected, "SyncEngine: the document of \(entryId) does not match its hash — entry left as it is")
            try? FileManager.default.removeItem(at: file)
            discardPending(entryId: entryId)
            return
        }
        pendingEntries[entryId]?.documentReceived = true
        pendingEntries[entryId]?.documentFile = file
        try flushIfComplete(entryId: entryId)
    }

    private func applyBookIfComplete(_ id: UUID) throws {
        guard let book = pendingBooks[id], book.isComplete, let payload = book.payload else {
            syncLog(.waiting, "SyncEngine: Book \(id) waiting for more resources...")
            return
        }
        syncLog(.completed, "SyncEngine: Book \(id) complete and verified, applying")
        let r = book.record

        // It appeared meanwhile (a backup restore): the next merge compares the two as usual. Asked before anything is
        // staged: a book that is here can still have its files in staging.
        guard try folder(id) == nil else {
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
                try read(FetchDescriptor<Folder>(), in: work).compactMap { f -> (String, String)? in
                    guard let hash = f.coverHash, let name = f.coverImageName else { return nil }
                    return (hash, name)
                }, uniquingKeysWith: { first, _ in first })
            var folders: [UUID: Folder] = [:]
            _ = insertFolder(r, into: work, localFolderMap: &folders, localCoverByHash: localCovers)
            guard let folder = folders[id] else { throw BookSyncError.invalid("folder") }
            folder.bookDataHash = r.bookDataHash
            let manifest = try Folder.manifest(of: payload)
            work.insert(manifest)
            folder.bookManifest = manifest

            let tombstoneIDs = Set(book.chapters.map(\.id) + [id])
            for tombstone in try read(FetchDescriptor<Tombstone>(), in: work)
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
            apply(try deferredNotes(book.notes, in: work), to: inserted, in: work)
            NoteAnchoring.reanchorNotes(ofEntries: Set(inserted.map(\.id)), in: work)
            try save(work)
        } catch {
            syncLog(.error, "SyncEngine: Book \(id) could not be saved: \(error) — nothing of it was kept")
            try? FileManager.default.removeItem(at: storage.stagingDirectory(of: id))
            discardPendingBook(id)
            if Self.isAboutWhatArrived(error) { return }
            throw error
        }
        storage.finish(id)

        // The book is in. Its place needs the chapters, and the cover may have arrived first.
        if let folder = try folder(id) {
            takeReadingPlace(of: folder, r.readingPlace)
            try save()
        }
        let coverFile = book.coverFile
        let chapters = book.chapters.map(\.id)
        pendingBooks.removeValue(forKey: id)
        for url in book.stagedFiles where url != coverFile?.url { try? FileManager.default.removeItem(at: url) }
        if let coverFile {
            try receiveCover(of: id, at: coverFile.url, hash: coverFile.hash)
        }
        // Chapters whose audio or timings arrived before the book can be applied now.
        for chapterID in chapters where pendingEntries[chapterID]?.bookID == id {
            try flushIfComplete(entryId: chapterID)
        }
    }

    /// A chapter of a book that arrives: its document and everything the peer's record says about it except the
    /// audio and the word timings, which are applied as an update once they have arrived.
    private func makeChapter(
        _ r: SyncManifest.EntryItem, document: Data, sourceRefs: Data?, waitsForMedia: Bool, in folder: Folder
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
        entry.takeContentFields(of: r.record)
        entry.sourceRefs = sourceRefs
        var peerPosition = position(of: r)
        if !peerPosition.fits(entry.textIdentity) { peerPosition.clearText() }
        entry.position = peerPosition
        entry.content = EntryContent(document: document)
        return entry
    }
}
