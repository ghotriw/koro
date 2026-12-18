import Foundation
import SwiftData

/// Keeps note ranges valid against the entry's current body.
enum NoteAnchoring {
    /// Re-locates every note of `entry` in its displayed text. A note whose quote is found
    /// gets the occurrence closest to its old position; otherwise it becomes unanchored
    /// (`rangeLocation = NSNotFound`) but keeps its quote and comment.
    /// Notes already pointing at their quote are left untouched (no version bump).
    static func reanchorNotes(of entry: Entry, in context: ModelContext) {
        let entryId = entry.id
        let descriptor = FetchDescriptor<Note>(predicate: #Predicate { $0.entryId == entryId })
        guard let notes = try? context.fetch(descriptor), !notes.isEmpty else { return }

        let text = MarkdownTextHelper.cleanText(from: entry.body) as NSString
        for note in notes where !note.isDeleted {
            let found = closestOccurrence(of: note.quote, in: text, near: note.rangeLocation)
            let newLocation = found?.location ?? NSNotFound
            // Use the matched length: a canonically-equivalent match can differ in length from the quote.
            let newLength = found?.length ?? 0
            if newLocation != note.rangeLocation || newLength != note.rangeLength {
                note.rangeLocation = newLocation
                note.rangeLength = newLength
                // The identity says what the range was last made in: now the entry's text, if it is known.
                let known = entry.projectionVersion != nil && entry.renderedTextHash != nil
                note.projectionVersion = known ? entry.projectionVersion : nil
                note.renderedTextHash = known ? entry.renderedTextHash : nil
                note.markAsUpdated()
            }
        }
    }

    /// Re-anchors notes for each of the given entry ids that exists locally.
    static func reanchorNotes(ofEntries entryIds: Set<UUID>, in context: ModelContext) {
        for entryId in entryIds {
            let descriptor = FetchDescriptor<Entry>(predicate: #Predicate { $0.id == entryId })
            if let entry = try? context.fetch(descriptor).first, !entry.isDeleted {
                reanchorNotes(of: entry, in: context)
            }
        }
    }

    private static func closestOccurrence(of quote: String, in text: NSString, near oldLocation: Int) -> NSRange? {
        guard !quote.isEmpty else { return nil }
        let target = oldLocation == NSNotFound ? 0 : oldLocation
        var best: NSRange?
        var searchRange = NSRange(location: 0, length: text.length)
        while searchRange.length > 0 {
            let found = text.range(of: quote, options: [], range: searchRange)
            guard found.location != NSNotFound else { break }
            if best == nil || abs(found.location - target) < abs(best!.location - target) {
                best = found
            }
            let next = found.location + 1
            searchRange = NSRange(location: next, length: text.length - next)
        }
        return best
    }
}
