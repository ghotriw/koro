import BookImport
import Foundation
import SwiftData

/// Keeps note ranges valid against the entry's current body.
public enum NoteAnchoring {
    /// Re-locates the notes of `entry` that were made in another text identity, in its projection. A note whose
    /// quote is still at its old place, or occurs once, gets that range and the entry's identity; otherwise it
    /// becomes unanchored (`rangeLocation = NSNotFound`) but keeps its quote and comment. Notes made in the
    /// entry's current identity are left untouched.
    ///
    /// The note's version never moves: its place follows from the text, and a version raised for it would win over a
    /// comment edited on another device. A sync carries an exact place without one (`SyncEngine.takePlace`).
    public static func reanchorNotes(of entry: Entry, in context: ModelContext) {
        let entryId = entry.id
        let descriptor = FetchDescriptor<Note>(predicate: #Predicate { $0.entryId == entryId })
        guard let notes = try? context.fetch(descriptor), !notes.isEmpty else { return }

        let projection = entry.projection
        let identity = entry.textIdentity
        let text = projection.text as NSString
        for note in notes where !note.isDeleted {
            // Made in this very text: the range is exact.
            if note.textIdentity == identity, note.range != nil { continue }
            let found = locate(note, in: text, after: entry.lastTextEdit)
            let newLocation = found?.location ?? NSNotFound
            // Use the matched length: a canonically-equivalent match can differ in length from the quote.
            let newLength = found?.length ?? 0
            // An unresolved note keeps the identity it was made in; a verified one takes the entry's.
            let newIdentity = found == nil ? note.textIdentity : identity
            if newLocation != note.rangeLocation || newLength != note.rangeLength || newIdentity != note.textIdentity {
                note.rangeLocation = newLocation
                note.rangeLength = newLength
                note.projectionVersion = newIdentity?.version
                note.renderedTextHash = newIdentity?.hash
            }
        }
    }

    /// Re-anchors notes for each of the given entry ids that exists locally.
    public static func reanchorNotes(ofEntries entryIds: Set<UUID>, in context: ModelContext) {
        for entryId in entryIds {
            let descriptor = FetchDescriptor<Entry>(predicate: #Predicate { $0.id == entryId })
            if let entry = try? context.fetch(descriptor).first, !entry.isDeleted {
                reanchorNotes(of: entry, in: context)
            }
        }
    }

    /// Where the note's quote is in `text`. When the edit that made this text is known and the note was made in the
    /// text before it, the old range is carried across the edit, and the quote must be there: a quote like "the"
    /// elsewhere is not taken for it. Without that, the quote must still be at its old place. Failing both, its
    /// only occurrence is taken; a quote that occurs more than once cannot be told from its twins without the text
    /// around it, which a note does not store yet, so it is not guessed: the note stays unresolved with its quote
    /// and comment.
    private static func locate(_ note: Note, in text: NSString, after edit: TextEdit?) -> NSRange? {
        guard !note.quote.isEmpty else { return nil }
        func quote(at range: NSRange) -> NSRange? {
            guard range.location >= 0, range.location <= text.length else { return nil }
            let rest = NSRange(location: range.location, length: text.length - range.location)
            let here = text.range(of: note.quote, options: .anchored, range: rest)
            return here.location != NSNotFound ? here : nil
        }
        if let old = note.range {
            if let edit, note.textIdentity == edit.from {
                if let moved = edit.map(old), let here = quote(at: moved) { return here }
            } else if let here = quote(at: old) {
                return here
            }
        }
        var found: NSRange?
        var searchRange = NSRange(location: 0, length: text.length)
        while searchRange.length > 0 {
            let next = text.range(of: note.quote, options: [], range: searchRange)
            guard next.location != NSNotFound else { break }
            if found != nil { return nil }
            found = next
            let start = next.location + 1
            searchRange = NSRange(location: start, length: text.length - start)
        }
        return found
    }
}
