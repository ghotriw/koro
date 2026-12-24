import Foundation
import KoroLibrary
import SwiftData

/// Notes. They need nothing but their record, and wait only for their entry.
extension SyncEngine {
    /// Notes need no resource transfer: the remote record is the whole note, so it's applied directly.
    /// When the local copy is newer nothing is sent — the peer applies it from our manifest.
    /// Returns the note's entry id when a remote record was applied or inserted.
    func processNoteDiff(
        id: UUID, local: Note?, remote: NoteRecord?,
        localTomb: Tombstone?, remoteTomb: SyncManifest.TombstoneRecord?,
        localEntryMap: [UUID: Entry]
    ) -> UUID? {
        switch (local, remote, localTomb, remoteTomb) {

        case (let l?, let r?, _, _):
            if Self.winner(r, l) == .remote {
                syncLog(.note, "Note \(id): remote newer (v\(r.version) vs local v\(l.version)) → update")
                applyNoteRecord(r, to: l)
                return r.entryId
            }
            takePlace(of: r, for: l, in: localEntryMap[l.entryId])

        case (let l?, nil, _, let rt?):
            if rt.version >= l.version {
                if itemsInUse.holdBack([id]) {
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
                if insertNote(r, entry: localEntryMap[r.entryId]) {
                    context.delete(lt)
                    return r.entryId
                }
            } else {
                syncLog(.skipped, "Note \(id): SKIPPED — local tombstone v\(lt.version) ≥ remote v\(r.version)")
            }

        case (nil, let r?, nil, _):
            if insertNote(r, entry: localEntryMap[r.entryId]) {
                return r.entryId
            }

        case (_?, nil, _, nil), (nil, nil, _, _):
            break
        }
        return nil
    }

    /// The same note, placed by the peer in the very text this device has now, while the place here was made in another:
    /// the peer's is exact. The place has no version of its own (`NoteAnchoring`).
    func takePlace(of r: NoteRecord, for l: Note, in entry: Entry?) {
        guard Self.winner(r, l) == .neither,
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
    private func insertNote(
        _ r: NoteRecord, entry: Entry?
    ) -> Bool {
        guard let entry, !entry.isDeleted else {
            syncLog(.skipped, "Note \(r.id): SKIPPED — its entry \(r.entryId) doesn't exist locally")
            return false
        }
        context.insert(makeNote(r))
        return true
    }

    private func makeNote(_ r: NoteRecord) -> Note {
        syncLog(.note, "Note \(r.id): new remote → insert")
        return Note(r)
    }

    /// Notes deferred until their entry is applied, with what the library has of them. Read before anything changes, so
    /// that a failed read changes nothing.
    struct DeferredNotes {
        let records: [NoteRecord]
        let notes: [UUID: Note]
        let tombstones: [UUID: Tombstone]
    }

    func deferredNotes(
        _ records: [NoteRecord], in other: ModelContext? = nil
    ) throws -> DeferredNotes {
        guard !records.isEmpty else { return DeferredNotes(records: [], notes: [:], tombstones: [:]) }
        let ids = records.map(\.id)
        let notes = try read(FetchDescriptor<Note>(predicate: #Predicate { ids.contains($0.id) }), in: other)
        let tombstones = try read(FetchDescriptor<Tombstone>(predicate: #Predicate { ids.contains($0.id) }), in: other)
        return DeferredNotes(
            records: records,
            notes: Dictionary(
                notes.filter { !$0.isDeleted }.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first }),
            tombstones: Dictionary(tombstones.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first }))
    }

    /// Applies deferred notes, with the same rules as `processNoteDiff`. Their entries are in the context now.
    func apply(_ deferred: DeferredNotes, to entries: [Entry], in other: ModelContext? = nil) {
        let context = other ?? context
        let entries = Dictionary(entries.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for r in deferred.records {
            if let l = deferred.notes[r.id] {
                if Self.winner(r, l) == .remote { applyNoteRecord(r, to: l) }
                takePlace(of: r, for: l, in: entries[l.entryId])
            } else if let lt = deferred.tombstones[r.id], r.version <= lt.version {
                syncLog(.skipped, "Note \(r.id): SKIPPED — local tombstone v\(lt.version) ≥ remote v\(r.version)")
            } else {
                if let lt = deferred.tombstones[r.id] { context.delete(lt) }
                context.insert(makeNote(r))
            }
        }
    }

    private func applyNoteRecord(_ r: NoteRecord, to l: Note) {
        l.takeContents(of: r)
        l.updatedAt = r.updatedAt
        l.version = r.version
        l.observedVersion = max(r.observedVersion, r.version)
    }
}
