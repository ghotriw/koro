import Foundation

// The rules of the continuous reader that need no view (docs/books-continuous-reading.md, decisions 1, 6 and 7), as
// functions so that they can be tested.

/// Which reader opens an entry (decision 1).
nonisolated enum ReaderKind: Equatable {
    /// Today's reader of one entry.
    case entry
    /// The continuous reader of the book the entry belongs to.
    case book
    /// A read-only view of the whole text of an auxiliary chapter, which is not part of the scroll.
    case sheet

    /// A primary chapter of a book whose chapters are documents opens in the continuous reader, an auxiliary one in
    /// the read-only view. Markdown entries and every collection open in today's reader.
    static func choose(folderKind: FolderKind?, contentKind: EntryContentKind, isPrimary: Bool) -> ReaderKind {
        guard folderKind == .book, contentKind == .document else { return .entry }
        return isPrimary ? .book : .sheet
    }
}

extension Entry {
    @MainActor
    var readerKind: ReaderKind {
        ReaderKind.choose(folderKind: folder?.kind, contentKind: contentKind, isPrimary: isPrimary)
    }
}

/// The current chapter of the book reader (decision 6): the last event decides. Following playback comes with
/// playback in the reader (step 4).
nonisolated enum CurrentChapter {
    enum Event: Equatable {
        /// The user chose a chapter or a place in it: the book screen, Resume, the contents, the chapter list, a note,
        /// previous or next chapter.
        case chose(UUID)
        /// A manual scroll stopped with the reading line at this book offset.
        case scrolled(toOffset: Int)
    }

    /// The current chapter after `event`. A chosen chapter stays current even when it is too short to reach the
    /// reading line or sits at the end of the book. After a scroll it is the chapter at the reading line; where no
    /// chapter lies there (a placeholder, a chapter of only images), the current one stays.
    static func after(_ event: Event, current: UUID, in map: BookTextMap) -> UUID {
        switch event {
        case .chose(let id):
            return id
        case .scrolled(let offset):
            guard map.length > 0 else { return current }
            // A chapter of only images has no text, so no offset belongs to it: a scroll never makes it current.
            guard let id = map.chapterID(atCharacter: min(max(offset, 0), map.length - 1)),
                let range = map.bookRange(of: id), range.length > 0
            else { return current }
            return id
        }
    }
}

/// When the reader saves a chapter's reading place (decision 7). Only for chapters without audio, and only when the
/// user reads or names a place, never when the reader only shows one.
nonisolated enum ReadingPlaceSaving {
    enum Cause: Equatable {
        /// A manual scroll stopped.
        case manualScroll
        /// A chapter opened: from a contents anchor or a note, `range` is the place; from the book screen, Resume,
        /// a contents item without an anchor or a row of the chapter list there is none, and the chapter opens at
        /// its saved place.
        case opening(range: NSRange?)
        /// Previous or next chapter.
        case neighbouringChapter
        /// A note chosen in the notes sheet.
        case note
        /// Opening after a relaunch, restoring the place after a font change, following playback.
        case restoringOrFollowing
    }

    static func saves(_ cause: Cause, chapterHasAudio: Bool) -> Bool {
        guard !chapterHasAudio else { return false }
        switch cause {
        case .manualScroll, .neighbouringChapter, .note: return true
        case .opening(let range): return range != nil
        case .restoringOrFollowing: return false
        }
    }
}

/// Where a chapter opens in the book (decision 7 and step 3): its place if it has one, else its start.
nonisolated enum BookOpening {
    /// The book offset to reveal when a chapter opens. `startRange` is a chapter range (a note or a contents anchor),
    /// `savedPlace` the chapter's reading place. A chapter that is not readable here opens at its placeholder,
    /// else the book's start.
    static func offset(chapter: UUID, startRange: NSRange?, savedPlace: Int?, in map: BookTextMap) -> Int {
        if let startRange, let book = map.bookOffset(chapter: chapter, offset: startRange.location) { return book }
        if let savedPlace, let book = map.bookOffset(chapter: chapter, offset: savedPlace) { return book }
        if let start = map.bookRange(of: chapter)?.location { return start }
        return map.placeholderRange(of: chapter)?.location ?? 0
    }

    /// The chapter `delta` places from `id` in reading order, auxiliary chapters included.
    static func neighbour(of id: UUID, by delta: Int, in order: [UUID]) -> UUID? {
        guard let index = order.firstIndex(of: id), order.indices.contains(index + delta) else { return nil }
        return order[index + delta]
    }

    /// A range that scrolls to the start of a chapter: its first character. A chapter without text has none: the
    /// separator before it, which belongs to it, or the one after it at the start of the book. Nil for a book
    /// without text.
    static func startRange(of chapter: UUID, in map: BookTextMap) -> NSRange? {
        guard map.length > 0 else { return nil }
        let start = offset(chapter: chapter, startRange: nil, savedPlace: nil, in: map)
        let empty = map.bookRange(of: chapter)?.length == 0
        let character = empty && start > 0 ? start - 1 : start
        return NSRange(location: min(character, map.length - 1), length: 1)
    }
}

extension BookTextMap {
    /// The chapter holding the character at `offset` and its offset there. Nil for a separator, a placeholder and
    /// outside the text: a tap there is on no chapter's text.
    func chapterPlace(atCharacter offset: Int) -> (entryID: UUID, offset: Int)? {
        guard let id = chapterID(atCharacter: offset), let range = bookRange(of: id), range.length > 0,
            offset >= range.location, offset < range.location + range.length
        else { return nil }
        return (id, offset - range.location)
    }

    /// The chapter at the reading line and the place in it. A separator belongs to the chapter after it, whose
    /// start is its place. Nil where no chapter with text lies.
    func chapterPlace(atReadingLine offset: Int) -> (entryID: UUID, offset: Int)? {
        guard length > 0, let id = chapterID(atCharacter: min(max(offset, 0), length - 1)),
            let range = bookRange(of: id), range.length > 0
        else { return nil }
        return (id, max(0, min(offset - range.location, range.length)))
    }
}

extension BookTextMap {
    /// A note's range at the book's offsets, when the note was made in the text the book was built from.
    func bookRange(of note: Note) -> NSRange? {
        guard let identity = identity(of: note.entryId), let range = note.range(in: identity) else { return nil }
        return bookRange(chapter: note.entryId, range: range)
    }
}
