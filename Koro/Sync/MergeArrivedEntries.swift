import BookImport
import Foundation
import KoroLibrary
import SwiftData

/// An entry all of whose files have arrived: decide what it gets, put its audio in place, apply it.
extension SyncEngine {
    /// All that an entry gets from what arrived, worked out before anything changes.
    private struct ArrivedEntry {
        let pending: PendingEntry
        /// The entry here; nil for a new one.
        let existing: Entry?
        let folder: Folder?
        /// Of the entry, when it was deleted here and comes back.
        let tombstones: [Tombstone]
        let notes: DeferredNotes
        let document: Data?
        /// The text it has afterwards.
        let text: AudioLibrary.TimedText
        /// Set when the recording here stays: its timings in that text.
        let keptTimings: Data?
        let tokens: Data?
        /// Audio to install.
        let audio: Audio?

        struct Audio {
            let file: URL
            let destination: URL
            let hash: String
        }

        var record: SyncManifest.EntryItem { pending.record }
        var timingsIdentity: TextIdentity? {
            TextIdentity(version: record.tokensProjectionVersion, hash: record.tokensTextHash)
        }
    }

    /// Applies the entry once the last thing it waits for is here. All or nothing: an entry that cannot be applied keeps its
    /// version, so the next merge asks again.
    func flushIfComplete(entryId: UUID) throws {
        guard let pending = pendingEntries[entryId] else { return }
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
        defer { discardPending(entryId: entryId) }

        // It can have been deleted here meanwhile. An insert whose entry appeared (a backup restore) would overwrite it;
        // the next merge compares the two as usual.
        let existing = try entry(entryId)
        guard pending.isInsert == (existing == nil) else { return }
        if pending.audioOnly { return try installFetchedAudio(pending, for: existing) }

        guard let arrived = try prepare(pending, for: existing), let entry = try apply(arrived) else { return }
        try save()
        // The chapter is applied, so the place that waited for it can be judged against its text identity.
        if let folder = entry.folder, let place = pendingReadingPlaces[folder.id], place.entryID == entryId {
            pendingReadingPlaces.removeValue(forKey: folder.id)
            if takeReadingPlace(of: folder, place) { try save() }
        }
    }

    // MARK: - Deciding

    /// Reads and checks everything the entry is made of. Nil, with nothing changed, when the entry stays as it is.
    private func prepare(_ pending: PendingEntry, for existing: Entry?) throws -> ArrivedEntry? {
        let r = pending.record
        let id = r.id
        // The user can have edited the entry while its resources were on their way: that edit is newer now.
        if let existing, Self.winner(r, existing) != .remote {
            syncLog(.skipped, "SyncEngine: Entry \(r.id) changed here meanwhile — left as it is")
            return nil
        }
        var document: Data?
        if pending.needsDocument {
            guard let file = pending.documentFile, let data = try? Data(contentsOf: file) else { return nil }
            document = data
        }
        let projection = textAfterApplying(pending, to: existing, document: document)
        let text = AudioLibrary.TimedText(projection)
        var keptTimings: Data?
        if let existing {
            switch AudioLibrary.fateOfRecording(
                of: existing, text: projection, audioHash: r.audioHash,
                audioIsRecording: r.audioHash != nil && r.audioOrigin?.generated == nil, deleted: r.deletedRecordings)
            {
            case .givesWay: break
            case .stays(let timings): keptTimings = timings
            case .blocks:
                syncLog(
                    .rejected,
                    "SyncEngine: Entry \(r.id): the peer's copy would cost the recording here — left as it is")
                return nil
            }
        }
        var audio: ArrivedEntry.Audio?
        if pending.needsAudio, keptTimings == nil {
            audio = receivedAudio(of: pending)
            if audio == nil { return nil }
        }
        let arrived = ArrivedEntry(
            pending: pending, existing: existing, folder: try r.folderId.flatMap { try folder($0) },
            tombstones: try read(FetchDescriptor<Tombstone>(predicate: #Predicate { $0.id == id })),
            notes: try deferredNotes(pending.notes), document: document, text: text, keptTimings: keptTimings,
            tokens: pending.isInsert || pending.needsTokens ? pending.tokensData : existing?.tokens, audio: audio)

        // The entry's audio, here or on another device, never comes without the timings of its text.
        if r.audioHash != nil, keptTimings == nil {
            do {
                guard r.tokensAudioHash == r.audioHash else { throw AudioLibrary.UnusableTimings.noWords }
                try AudioLibrary.requireUsable(arrived.tokens, identity: arrived.timingsIdentity, for: text)
            } catch {
                syncLog(
                    .rejected, "SyncEngine: Entry \(r.id): its timings do not fit its text and audio — left as it is")
                return nil
            }
        }
        return arrived
    }

    private func receivedAudio(of pending: PendingEntry) -> ArrivedEntry.Audio? {
        let r = pending.record
        // The peer's audio can change after it sent its manifest: its timings would then belong to other audio.
        guard let file = pending.audioLocalURL, let hash = r.audioHash, pending.receivedAudioHash == hash else {
            syncLog(.rejected, "SyncEngine: audio of \(r.id) is not the one its record names — discarded")
            return nil
        }
        do {
            let destination = try Self.audioDestination(for: file, id: r.id, hash: hash, in: LibraryFiles.current.audio)
            return ArrivedEntry.Audio(file: file, destination: destination, hash: hash)
        } catch {
            syncLog(.error, "SyncEngine: Cannot read received audio: \(error)")
            return nil
        }
    }

    /// The text the entry has once `pending` is applied.
    private func textAfterApplying(_ pending: PendingEntry, to existing: Entry?, document: Data?)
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

    // MARK: - Applying

    /// Puts the audio in place and changes the entry with it. Nil, with nothing changed, when the audio does not fit.
    private func apply(_ arrived: ArrivedEntry) throws -> Entry? {
        let r = arrived.record
        let entry =
            arrived.existing
            ?? Entry(
                id: r.id, title: r.title, body: arrived.pending.bodyText, createdAt: r.createdAt,
                updatedAt: r.updatedAt,
                sortOrder: r.sortOrder)
        let previousTokens = entry.tokens
        func update(_ entry: Entry) {
            if arrived.existing == nil { fill(entry, from: arrived) } else { change(entry, to: arrived) }
        }
        guard let audio = arrived.audio, let tokens = arrived.tokens, let identity = arrived.timingsIdentity else {
            update(entry)
            // Installing audio does this itself; here timings or a position arrived without it.
            if arrived.existing == nil {
                entry.keepPlaceAsText()
            } else {
                entry.keepPlaceAsText(previousTimings: previousTokens)
            }
            return entry
        }
        do {
            try keepReceived(audio.file, as: audio.destination)
            try AudioLibrary.install(
                audio.destination, as: audio.destination, in: entry, tokens: tokens, timingsIdentity: identity,
                text: arrived.text, hash: audio.hash, discard: discardAfterSave, update: update)
            return entry
        } catch {
            syncLog(.error, "SyncEngine: Failed to install audio for \(r.id): \(error)")
            if Self.isAboutWhatArrived(error) { return nil }
            throw error
        }
    }

    /// A new entry, or one that comes back.
    private func fill(_ entry: Entry, from arrived: ArrivedEntry) {
        let (r, pending) = (arrived.record, arrived.pending)
        for tombstone in arrived.tombstones { context.delete(tombstone) }
        entry.folder = arrived.folder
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
        entry.takeContentFields(of: r.record)
        if let document = arrived.document { entry.setDocument(document) }
        if entry.contentKind == .markdown { entry.recordBodyIdentity() }
        // An offset made in another text means nothing here.
        var peerPosition = position(of: r)
        if !peerPosition.fits(entry.textIdentity) { peerPosition.clearText() }
        entry.position = peerPosition
        entry.setTimings(
            pending.tokensData, projectionVersion: r.tokensProjectionVersion, textHash: r.tokensTextHash,
            audioHash: r.tokensAudioHash)
        context.insert(entry)
        apply(arrived.notes, to: [entry])
        NoteAnchoring.reanchorNotes(of: entry, in: context)
    }

    /// The entry here takes the peer's record.
    private func change(_ entry: Entry, to arrived: ArrivedEntry) {
        let (r, pending) = (arrived.record, arrived.pending)
        // First, while the entry still describes the audio being removed.
        if arrived.keptTimings != nil {
            syncLog(.entry, "SyncEngine: Entry \(r.id): the recording here stays, with the peer's text")
            entry.keepPlaceAsText()
        } else if pending.removesAudio {
            syncLog(.audioDropped, "SyncEngine: Entry \(r.id): peer's text edit dropped its audio — removing ours")
            AudioLibrary.removeAudio(from: entry, discard: discardAfterSave)
        }
        applyEntryMetadata(r, to: entry, folder: arrived.folder, keepsAudio: arrived.keptTimings != nil)
        if let document = arrived.document { entry.setDocument(document) }
        if pending.needsBody {
            entry.replaceBody(pending.bodyText)
            entry.bodyHash = r.bodyHash ?? FileHashing.sha256(string: pending.bodyText)
        }
        if let timings = arrived.keptTimings {
            entry.setTimings(
                timings, projectionVersion: arrived.text.identity.version, textHash: arrived.text.identity.hash,
                audioHash: entry.audioHash)
            // Newer than the peer's record, so that the recording reaches the other devices.
            entry.markAsUpdated()
        } else if pending.needsTokens || (pending.removesAudio && r.audioHash != nil) {
            // Also the same timings under audio that is not here yet: they went with the old audio.
            entry.setTimings(
                arrived.tokens, projectionVersion: r.tokensProjectionVersion, textHash: r.tokensTextHash,
                audioHash: r.tokensAudioHash)
        } else {
            adoptTimingsIdentity(of: r, in: entry)
        }
        // Peer notes point into the new body; notes created only here still point into the old one.
        apply(arrived.notes, to: [entry])
        NoteAnchoring.reanchorNotes(of: entry, in: context)
        if let audio = arrived.audio { entry.position.dropSecondsThatCannotFollow(to: audio.hash) }
        // Again: the peer's text position applies only now that its text is here.
        mergePosition(remote: r, local: entry)
    }

    /// The file of audio missing here has arrived. It is taken only if it is the audio this entry names (its hash is
    /// checked) and the entry still lacks it; nothing else of the entry changes, and no version moves.
    private func installFetchedAudio(_ pending: PendingEntry, for entry: Entry?) throws {
        guard let entry, entry.localAudioState == .missing, let hash = entry.audioHash,
            hash == pending.record.audioHash, let file = pending.audioLocalURL,
            let tokens = entry.tokens, entry.timingsAreCurrent,
            pending.receivedAudioHash == hash
        else {
            syncLog(.rejected, "SyncEngine: fetched audio for \(pending.record.id) is not the audio wanted — discarded")
            return
        }
        do {
            try AudioLibrary.requireUsable(tokens, identity: entry.textIdentity, for: .init(entry.projection))
            let destination = try Self.audioDestination(
                for: file, id: entry.id, hash: hash, in: LibraryFiles.current.audio)
            try keepReceived(file, as: destination)
            try AudioLibrary.install(
                destination, as: destination, in: entry, tokens: tokens,
                timingsIdentity: entry.textIdentity, hash: hash, discard: discardAfterSave, update: { _ in },
                commit: { try save() })
        } catch {
            syncLog(.error, "SyncEngine: Failed to install fetched audio for \(entry.id): \(error)")
            if !Self.isAboutWhatArrived(error) { throw error }
        }
    }

    // MARK: - Audio files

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
    private func keepReceived(_ file: URL, as destination: URL) throws {
        let fm = FileManager.default
        if fm.fileExists(atPath: destination.path) {
            _ = try fm.replaceItemAt(destination, withItemAt: file)
        } else {
            try fm.moveItem(at: file, to: destination)
        }
        replacedFiles.removeAll { $0.lastPathComponent == destination.lastPathComponent }
    }

    /// At launch, before any sync: removes received audio that no entry names, left by a run whose save failed before the
    /// app ended. Only files with the names `audioDestination` gives. Nothing is removed when the library cannot be read.
    static func sweepUnnamedAudio(in context: ModelContext, directory: URL = LibraryFiles.current.audio) {
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        let received = files.filter {
            $0.lastPathComponent.wholeMatch(of: /[0-9A-F]{8}(-[0-9A-F]{4}){3}-[0-9A-F]{12}-[0-9a-f]{64}\.(m4a|caf)/)
                != nil
        }
        guard !received.isEmpty else { return }
        var descriptor = FetchDescriptor<Entry>()
        descriptor.propertiesToFetch = [\.audioFileName]
        guard let entries = try? context.fetch(descriptor) else { return }
        let named = Set(entries.compactMap(\.audioFileName))
        for file in received where !named.contains(file.lastPathComponent) {
            syncLog(.deleted, "SyncEngine: removing \(file.lastPathComponent), which no entry names")
            try? FileManager.default.removeItem(at: file)
        }
    }
}
