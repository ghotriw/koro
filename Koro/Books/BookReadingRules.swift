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

/// The current chapter of the book reader (decision 6): the last event decides.
nonisolated enum CurrentChapter {
    enum Event: Equatable {
        /// The user chose a chapter or a place in it: the book screen, Resume, the contents, the chapter list, a note,
        /// previous or next chapter.
        case chose(UUID)
        /// A manual scroll stopped with the reading line at this book offset.
        case scrolled(toOffset: Int)
    }

    /// The chapter that becomes current when the session moves to `sessionChapter`, which is the chapter of the
    /// spoken word. Only a reader that follows playback goes with it (decision 6, second event): a free one stays on
    /// the chapter it shows, and so does one when the session holds nothing of this book (`chapters`, the reading
    /// order) or a chapter that is not part of the flow.
    static func afterSessionMoved(
        to sessionChapter: UUID?, following: Bool, current: UUID, chapters: [UUID]
    ) -> UUID {
        guard following, let sessionChapter, chapters.contains(sessionChapter) else { return current }
        return sessionChapter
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

/// A place in a book's text as the chapter and the offset in it. Two places are equal when both are.
nonisolated struct BookPlace: Equatable, Hashable, Sendable {
    var chapter: UUID
    var offset: Int
}

/// How the reader of a book is entered (docs/books-plan.md, "Which control does what").
nonisolated enum BookEntryPoint: Hashable {
    /// Resume on the book screen: the book's reading place.
    case resume
    /// A contents item without an anchor, a row of the chapter list: the chapter's start.
    case chapterStart
    /// A contents anchor or a note: the place, in the chapter's own offsets.
    case place(NSRange)
    /// The mini-player: the session's place, following it.
    case session

    var namedRange: NSRange? {
        if case .place(let range) = self { return range }
        return nil
    }
}

/// When the reader saves the book's reading place (decision 7). Whether the chapter has audio makes no difference.
/// The user reads or names a place, never when the reader only shows one, and nothing while playback intends to play
/// a chapter of this book: playback has priority.
nonisolated enum ReadingPlaceSaving {
    enum Cause: Equatable {
        /// A manual scroll stopped.
        case manualScroll
        /// A chapter opened at a place the user named: from a contents anchor or a note, `range` is the place; from a
        /// contents item without an anchor or a row of the chapter list there is none, and it is the chapter's start.
        case opening(range: NSRange?)
        /// Previous or next chapter.
        case neighbouringChapter
        /// A note chosen in the notes sheet.
        case note
        /// Resume, opening after a relaunch, restoring the place after a font change, following playback.
        case restoringOrFollowing
    }

    static func saves(_ cause: Cause, playbackHoldsBook: Bool) -> Bool {
        guard !playbackHoldsBook else { return false }
        switch cause {
        case .manualScroll, .opening, .neighbouringChapter, .note: return true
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

// MARK: - Playback in the reader (decision 8)

/// Whether the reader keeps the spoken word in sight. A state of the reader, not a timeout.
nonisolated enum PlaybackFollowing {
    enum Event: Equatable {
        /// The user pressed Play (not Pause) in the reader.
        case pressedPlay
        /// The user tapped a word that starts playback there.
        case tappedWord
        /// The user went back to playback: the "Back to playback" button or the mini-player.
        case wentBack
        /// The user pressed Previous or Next in the player: the session moved and the screen goes with it.
        case movedPlayer
        /// The user chose a place: a contents item, a note, previous or next chapter.
        case chosePlace
        /// A manual scroll stopped. `wordOnScreen` is nil when no word is highlighted; `playing` is whether playback
        /// intends to play.
        case scrollStopped(wordOnScreen: Bool?, playing: Bool)
    }

    /// Whether the reader opens following: the session holds a chapter of the book the user has played, and the place
    /// the reader opens at equals the text coordinate of its audio position (`audioPlace`: the chapter and the
    /// offset; the chapter's start without current timings). A place the user named (a note, a contents item, a
    /// chapter) is a choice of place, so it never follows. Free otherwise, even in the session's chapter.
    static func opens(opensAt place: BookPlace?, audioPlace: BookPlace?, sessionIsPlayed: Bool, atNamedPlace: Bool)
        -> Bool
    {
        guard sessionIsPlayed, !atNamedPlace, let place, let audioPlace else { return false }
        return place == audioPlace
    }

    /// The state after `event`. A manual scroll while paused or stopped makes the reader free, with the word on
    /// screen or not: the user reads on. While playing, one that leaves the word on screen, or has no word to lose,
    /// changes nothing: a following reader keeps following and a free one stays free.
    static func after(_ event: Event, following: Bool) -> Bool {
        switch event {
        case .pressedPlay, .tappedWord, .wentBack, .movedPlayer: true
        case .chosePlace: false
        case .scrollStopped(let wordOnScreen, let playing):
            !playing || wordOnScreen == false ? false : following
        }
    }
}

/// What takes the reader back to playback (decision 8).
nonisolated enum PlaybackReturn: Equatable {
    /// The existing mini-player.
    case miniPlayer
    /// The compact "Back to playback" button.
    case backButton
    /// Nothing extra.
    case nothing

    /// - Parameters:
    ///   - currentIsSessionChapter: the current chapter is the one the session holds.
    ///   - sessionIsPlayed: the user has played the session, so it is playing or paused (not a preview).
    ///   - following: the reader follows playback.
    static func control(currentIsSessionChapter: Bool, sessionIsPlayed: Bool, following: Bool) -> PlaybackReturn {
        guard sessionIsPlayed else { return .nothing }
        if !currentIsSessionChapter { return .miniPlayer }
        return following ? .nothing : .backButton
    }

    /// What tapping the mini-player does with the chapter the session holds.
    enum Tap: Equatable {
        /// Scroll this reader to the word and follow.
        case scrollThisReader
        /// Open the chapter's own reader, as everywhere else.
        case openReader
    }

    static func tap(sessionChapter: UUID, inChaptersOfThisBook chapters: [UUID]) -> Tap {
        chapters.contains(sessionChapter) ? .scrollThisReader : .openReader
    }
}

extension BookOpening {
    /// Where a chapter opens, when it may have a place of listening: the audio's place, a word of the chapter
    /// (`listening`, in the chapter's own offsets), takes the place of the reading place. A named place still comes
    /// first.
    static func offset(
        chapter: UUID, startRange: NSRange?, listening: NSRange?, savedPlace: Int?, in map: BookTextMap
    ) -> Int {
        offset(
            chapter: chapter, startRange: startRange, savedPlace: listening?.location ?? savedPlace, in: map)
    }
}
