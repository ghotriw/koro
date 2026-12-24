import Foundation
import KoroLibrary
import SwiftData

/// Entries: what to do with a peer's record, and what of it is waited for. Applying it is in MergeArrivedEntries.swift.
extension SyncEngine {
    struct PendingEntry {
        let record: SyncManifest.EntryItem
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
        var notes: [NoteRecord] = []

        var isComplete: Bool {
            (!needsBody || bodyReceived) && (!needsDocument || documentReceived) && (!needsAudio || audioReceived)
                && (!needsTokens || tokensReceived)
        }
    }

    func processEntryDiff(
        id: UUID, local: Entry?, remote: SyncManifest.EntryItem?,
        localTomb: Tombstone?, remoteTomb: SyncManifest.TombstoneRecord?,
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
            if Self.winner(r, l) == .remote {
                syncLog(
                    .entry,
                    "Entry \(id) [\(l.title)]: remote newer (v\(r.version) vs local v\(l.version)) → stage update")
                stageOrApplyUpdate(
                    r, existing: l, localFolderMap: localFolderMap, deviceID: deviceID)
            } else if Self.winner(r, l) == .local {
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
    func setPending(_ p: PendingEntry) {
        discardPending(entryId: p.record.id)
        pendingEntries[p.record.id] = p
    }

    /// The file of this entry's audio is missing here and the peer's record names the same audio: ask for it by
    /// expecting it, which is what lets it be accepted. Freed audio is not asked for until the user asks (its state
    /// is then missing). A peer that wants the file itself cannot have it to give.
    func requestMissingAudio(_ r: SyncManifest.EntryItem, for l: Entry, deviceID: UUID) {
        guard l.localAudioState == .missing, let hash = l.audioHash, r.audioHash == hash,
            pendingEntries[l.id] == nil
        else { return }
        syncLog(.entry, "Entry \(l.id) [\(l.title)]: audio file missing here, peer names the same audio → expect it")
        setPending(
            PendingEntry(
                record: r, deviceID: deviceID, isInsert: false, needsBody: false, needsAudio: true, needsTokens: false,
                audioOnly: true))
    }

    func discardPending(entryId: UUID) {
        if let staged = pendingEntries[entryId]?.audioLocalURL {
            try? FileManager.default.removeItem(at: staged)
        }
        if let staged = pendingEntries[entryId]?.documentFile {
            try? FileManager.default.removeItem(at: staged)
        }
        pendingEntries.removeValue(forKey: entryId)
        pendingReadingPlaces = pendingReadingPlaces.filter { $0.value.entryID != entryId }
    }

    private func stageOrApplyUpdate(
        _ r: SyncManifest.EntryItem, existing l: Entry, localFolderMap: [UUID: Folder], deviceID: UUID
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
    func adoptTimingsIdentity(of r: SyncManifest.EntryItem, in l: Entry) {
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
    private func stageInsert(_ r: SyncManifest.EntryItem, deviceID: UUID) {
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
    func applyEntryMetadata(
        _ r: SyncManifest.EntryItem, to l: Entry, folder: Folder?, keepsAudio: Bool = false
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
            l.takeContentFields(of: r.record)
        }
        l.folder = folder
    }

    /// The peer's position.
    func position(of r: SyncManifest.EntryItem) -> ReadingPosition {
        ReadingPosition(
            textOffset: r.textOffset, textOffsetUpdatedAt: r.textOffsetUpdatedAt, seconds: r.lastPosition,
            secondsUpdatedAt: r.lastPositionUpdatedAt,
            audioHash: r.lastPosition == nil
                ? nil
                : ReadingPosition.audioHash(ofPeerPosition: r.lastPositionAudioHash, recordHash: r.audioHash),
            textProjectionVersion: r.textOffsetProjectionVersion, textHash: r.textOffsetTextHash)
    }

    func mergePosition(remote: SyncManifest.EntryItem, local: Entry) {
        let before = local.position
        // The peer's offset applies only to the text identity it was made in.
        let remotePosition = position(of: remote)
        local.position.merge(
            remotePosition, takesText: remotePosition.fits(local.textIdentity), audioHash: local.audioHash)
        guard local.position != before else { return }
        syncLog(.position, "Position \(local.id) [\(local.title)]: \(before) → \(local.position)")
    }

    func isInUse(_ entry: Entry, notes: [UUID: [UUID]]) -> Bool {
        let id = entry.id
        guard itemsInUse.holdBack([id] + (notes[id] ?? [])) else { return false }
        syncLog(.waiting, "Entry \(id) [\(entry.title)]: deleted elsewhere, open here — left for later")
        return true
    }

    // MARK: - Receiving

    func receiveText(of id: UUID, at file: URL, hash: String) throws {
        let data = try? Data(contentsOf: file)
        try? FileManager.default.removeItem(at: file)
        guard let pending = pendingEntries[id], pending.needsBody else { return }
        // The peer's text can change after it sent its manifest: this is then not the text the record describes.
        guard let text = data.flatMap({ String(data: $0, encoding: .utf8) }),
            pending.record.bodyHash.map({ $0 == hash }) ?? true
        else {
            syncLog(.rejected, "SyncEngine: text of \(id) is not the one its record names — discarded")
            discardPending(entryId: id)
            return
        }
        pendingEntries[id]?.bodyReceived = true
        pendingEntries[id]?.bodyText = text
        try flushIfComplete(entryId: id)
    }

    func receiveTimings(of id: UUID, at file: URL, hash: String) throws {
        let data = try? Data(contentsOf: file)
        try? FileManager.default.removeItem(at: file)
        guard let pending = pendingEntries[id], pending.needsTokens else { return }
        guard let data, pending.record.tokensHash.map({ $0 == hash }) ?? true else {
            discardPending(entryId: id)
            return
        }
        pendingEntries[id]?.tokensReceived = true
        pendingEntries[id]?.tokensData = data.isEmpty ? nil : data
        try flushIfComplete(entryId: id)
    }

    func receiveAudio(of id: UUID, at file: URL, hash: String) throws {
        // Accept audio only for an entry we requested; otherwise a peer could overwrite any local file.
        guard pendingEntries[id]?.needsAudio == true else { return discardUnrequested(file, .audio(id)) }
        // Stage the file where it was received; the destination file is only touched in flushIfComplete.
        if let previous = pendingEntries[id]?.audioLocalURL, previous != file {
            try? FileManager.default.removeItem(at: previous)
        }
        pendingEntries[id]?.audioReceived = true
        pendingEntries[id]?.audioLocalURL = file
        pendingEntries[id]?.receivedAudioHash = hash
        try flushIfComplete(entryId: id)
    }
}
