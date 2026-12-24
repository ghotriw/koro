import BookImport
import Foundation
import SwiftUI
import Testing

@testable import Koro
@testable import KoroLibrary

// MARK: - Fixtures

private func para(_ text: String) -> Block { Block(content: .paragraph(inlines: [.text(TextRun(text))])) }
private func picture() -> Block { Block(content: .image(BookImport.Image(resource: "pic.png", alt: "Map"))) }

private func chapter(_ id: UUID, _ blocks: [Block]) throws -> BookChapter {
    let document = ChapterDocument(blocks: blocks)
    let projection = try document.projection()
    return BookChapter(
        entryID: id,
        content: .init(
            identity: projection.identity, projection: projection,
            imagePlacements: document.imagePlacements(in: projection),
            blockStyles: ReaderBlockStyle.make(document: document, projection: projection)))
}

/// A book with a dedication and a short poem before chapter 1, so that several chapters fit on one screen, then
/// chapters 1 to 3 and an image-only plate.
private struct TestBook {
    let dedication = UUID()
    let poem = UUID()
    let one = UUID()
    let two = UUID()
    let three = UUID()
    let plate = UUID()
    let book: BookText

    init() throws {
        book = try BookText(chapters: [
            chapter(dedication, [para("For Anna")]),
            chapter(poem, [para("Roses are red,"), para("so is the door.")]),
            chapter(one, [para("Chapter one begins here and goes on for a while.")]),
            chapter(two, [para("Chapter two starts."), para("It has 😀 text.")]),
            chapter(plate, [picture()]),
            chapter(three, [para("Chapter three, the last one.")]),
        ])
    }

    var map: BookTextMap { book.map }
    func range(of id: UUID) -> NSRange { map.bookRange(of: id)! }
}

// MARK: - The choice of reader

@Test(arguments: [
    // (folder kind, content kind, primary, reader)
    (FolderKind.book, EntryContentKind.document, true, ReaderKind.book),
    // An auxiliary chapter opens in a read-only sheet, not in the book reader.
    (.book, .document, false, .sheet),
    // A Markdown entry, also in a book.
    (.book, .markdown, true, .entry),
    // A collection.
    (.collection, .document, true, .entry),
    (.collection, .markdown, true, .entry),
])
func theBookReaderOpensOnlyForAPrimaryDocumentChapterOfABook(
    folder: FolderKind, content: EntryContentKind, primary: Bool, expected: ReaderKind
) {
    #expect(ReaderKind.choose(folderKind: folder, contentKind: content, isPrimary: primary) == expected)
}

@Test func anEntryWithoutAFolderOpensInTheOneEntryReader() {
    #expect(
        ReaderKind.choose(folderKind: nil, contentKind: .document, isPrimary: true) == .entry)
}

@MainActor
@Test func anEntryAsksForItsReaderByItsFolderKindAndContent() throws {
    let book = Folder(name: "Book")
    book.kind = .book
    let chapter = Entry(title: "One", body: "", sortOrder: 0, folder: book)
    chapter.contentKind = .document
    let aside = Entry(title: "Aside", body: "", sortOrder: 1, folder: book)
    aside.contentKind = .document
    aside.isPrimary = false
    let markdown = Entry(title: "Note", body: "x", sortOrder: 2, folder: book)
    let collection = Folder(name: "Shelf")
    let loose = Entry(title: "Loose", body: "x", sortOrder: 0, folder: collection)

    #expect(chapter.readerKind == .book)
    #expect(aside.readerKind == .sheet)
    #expect(markdown.readerKind == .entry)
    #expect(loose.readerKind == .entry)
}

// MARK: - The current chapter

@Test func aChosenChapterIsCurrentEvenWhenTooShortToReachTheReadingLine() throws {
    let book = try TestBook()
    // The dedication opened from the contents: the reading line (here the poem's text) is not in it.
    let afterChoice = CurrentChapter.after(.chose(book.dedication), current: book.one, in: book.map)
    #expect(afterChoice == book.dedication)
    // The same line, reached by scrolling, belongs to the poem.
    let line = book.range(of: book.poem).location + 3
    #expect(CurrentChapter.after(.scrolled(toOffset: line), current: book.dedication, in: book.map) == book.poem)
}

@Test func theLastEventDecidesTheCurrentChapter() throws {
    let book = try TestBook()
    var current = book.one
    current = CurrentChapter.after(
        .scrolled(toOffset: book.range(of: book.two).location + 1), current: current, in: book.map)
    #expect(current == book.two)
    current = CurrentChapter.after(.chose(book.three), current: current, in: book.map)
    #expect(current == book.three)
    current = CurrentChapter.after(.scrolled(toOffset: 1), current: current, in: book.map)
    #expect(current == book.dedication)
}

@Test func theLastChapterIsCurrentWhenChosenAndWhenScrolledToTheEnd() throws {
    let book = try TestBook()
    #expect(CurrentChapter.after(.chose(book.three), current: book.one, in: book.map) == book.three)
    #expect(CurrentChapter.after(.scrolled(toOffset: book.map.length), current: book.one, in: book.map) == book.three)
    #expect(
        CurrentChapter.after(.scrolled(toOffset: book.map.length - 1), current: book.one, in: book.map) == book.three)
}

@Test func aScrollOnASeparatorMakesTheChapterAfterItCurrent() throws {
    let book = try TestBook()
    let separator = NSMaxRange(book.range(of: book.one))
    #expect(CurrentChapter.after(.scrolled(toOffset: separator), current: book.poem, in: book.map) == book.two)
}

@Test func aScrollNeverMakesAChapterOfOnlyImagesCurrentButChoosingItDoes() throws {
    let book = try TestBook()
    let plate = book.range(of: book.plate)
    #expect(plate.length == 0)
    // The separator before the plate belongs to it by the map, yet no text of it is on the line.
    #expect(book.map.chapterID(atCharacter: plate.location - 1) == book.plate)
    #expect(CurrentChapter.after(.scrolled(toOffset: plate.location - 1), current: book.two, in: book.map) == book.two)
    #expect(CurrentChapter.after(.chose(book.plate), current: book.two, in: book.map) == book.plate)
}

@Test func anEmptyBookKeepsTheCurrentChapter() throws {
    let id = UUID()
    let book = try BookText(chapters: [])
    #expect(CurrentChapter.after(.scrolled(toOffset: 5), current: id, in: book.map) == id)
}

// MARK: - The reading place (decision 7)

@Test(arguments: [
    // (cause, saves)
    (ReadingPlaceSaving.Cause.manualScroll, true),
    (.opening(range: NSRange(location: 4, length: 3)), true),  // a contents item with an anchor, a note
    (.note, true),
    // A contents item without an anchor, a row of the chapter list: the chapter's start is named.
    (.opening(range: nil), true),
    // Resume, after a relaunch, a font change, following playback.
    (.restoringOrFollowing, false),
])
func eachRowOfTheReadingPlaceTableSavesOrNot(cause: ReadingPlaceSaving.Cause, saves: Bool) {
    #expect(ReadingPlaceSaving.saves(cause, playbackHoldsBook: false) == saves)
}

@Test(arguments: [
    ReadingPlaceSaving.Cause.manualScroll, .opening(range: NSRange(location: 4, length: 3)), .opening(range: nil),
    .note, .restoringOrFollowing,
])
func nothingIsSavedWhilePlaybackIntendsToPlayAChapterOfTheBook(cause: ReadingPlaceSaving.Cause) {
    #expect(!ReadingPlaceSaving.saves(cause, playbackHoldsBook: true))
}

@Test func aChapterOpensAtItsRangeThenItsSavedPlaceThenItsStart() throws {
    let book = try TestBook()
    let start = book.range(of: book.two).location
    #expect(
        BookOpening.offset(chapter: book.two, startRange: NSRange(location: 5, length: 2), savedPlace: 9, in: book.map)
            == start + 5)
    #expect(BookOpening.offset(chapter: book.two, startRange: nil, savedPlace: 9, in: book.map) == start + 9)
    #expect(BookOpening.offset(chapter: book.two, startRange: nil, savedPlace: nil, in: book.map) == start)
    // A place outside the chapter is not one.
    #expect(BookOpening.offset(chapter: book.two, startRange: nil, savedPlace: 10_000, in: book.map) == start)
    #expect(BookOpening.offset(chapter: book.dedication, startRange: nil, savedPlace: nil, in: book.map) == 0)
}

@Test func aChapterThatCannotBeReadOpensAtItsPlaceholder() throws {
    let broken = UUID()
    let first = UUID()
    let book = try BookText(chapters: [try chapter(first, [para("Text")]), BookChapter(entryID: broken, content: nil)])
    #expect(
        BookOpening.offset(chapter: broken, startRange: nil, savedPlace: nil, in: book.map)
            == book.map.placeholderRange(of: broken)?.location)
    #expect(BookOpening.offset(chapter: UUID(), startRange: nil, savedPlace: nil, in: book.map) == 0)
}

@Test func scrollingToAChapterScrollsToItsFirstCharacterOrTheSeparatorOfAChapterWithoutText() throws {
    let book = try TestBook()
    #expect(
        BookOpening.startRange(of: book.two, in: book.map)
            == NSRange(location: book.range(of: book.two).location, length: 1))
    // The separator before it, which belongs to it.
    let plate = book.range(of: book.plate).location
    #expect(BookOpening.startRange(of: book.plate, in: book.map) == NSRange(location: plate - 1, length: 1))
    #expect(book.map.chapterID(atCharacter: plate - 1) == book.plate)
    #expect(BookOpening.startRange(of: book.dedication, in: book.map) == NSRange(location: 0, length: 1))
    #expect(BookOpening.startRange(of: book.three, in: book.map)?.length == 1)
}

@Test func theReadingLinePlaceIsLocalToItsChapter() throws {
    let book = try TestBook()
    let start = book.range(of: book.two).location
    let place = try #require(book.map.chapterPlace(atReadingLine: start + 4))
    #expect(place.entryID == book.two)
    #expect(place.offset == 4)
    // On the separator before it, the chapter's start.
    let separator = try #require(book.map.chapterPlace(atReadingLine: start - 1))
    #expect(separator.entryID == book.two)
    #expect(separator.offset == 0)
    // No chapter with text at the plate's place.
    #expect(book.map.chapterPlace(atReadingLine: book.range(of: book.plate).location - 1) == nil)
    // A tap on a separator is on no chapter's text.
    #expect(book.map.chapterPlace(atCharacter: start - 1) == nil)
    #expect(book.map.chapterPlace(atCharacter: start)?.offset == 0)
}

// MARK: - Notes

@Test func aNoteOfChapterThreeIsUnderlinedAtItsRangeInTheBook() throws {
    let book = try TestBook()
    let local = NSRange(location: 8, length: 5)  // "three"
    let note = Note(entryId: book.three, quote: "three", range: local)
    let identity = try #require(book.map.identity(of: book.three))
    note.projectionVersion = identity.version
    note.renderedTextHash = identity.hash

    let shown = try #require(book.map.bookRange(of: note))
    #expect(shown.location == book.range(of: book.three).location + 8)
    #expect((book.book.projection.text as NSString).substring(with: shown) == "three")
}

@Test func aNoteMadeInOtherTextOrOfAnUnknownChapterIsNotUnderlined() throws {
    let book = try TestBook()
    let stale = Note(entryId: book.one, quote: "x", range: NSRange(location: 0, length: 1))
    stale.projectionVersion = 1
    stale.renderedTextHash = "other"
    #expect(book.map.bookRange(of: stale) == nil)
    let stranger = Note(entryId: UUID(), quote: "x", range: NSRange(location: 0, length: 1))
    #expect(book.map.bookRange(of: stranger) == nil)
}

@MainActor
private func transcript(_ book: TestBook) -> TranscriptTextView {
    let map = book.map
    return TranscriptTextView(
        projection: book.book.projection, fontSize: 18, lineSpacing: 1.2, fontDesign: .standard, textOpacity: 1,
        highlightColor: .yellow, displayMap: book.book.displayMap, onWordTapped: { _ in },
        imagePlacements: book.book.imagePlacements, allowsNote: { map.chapterRange(of: $0) != nil })
}

@MainActor
@Test func aSelectionAcrossAChapterBoundaryIsNotOfferedAsANote() throws {
    let book = try TestBook()
    let view = transcript(book)
    let two = book.range(of: book.two)
    let one = book.range(of: book.one)
    let displayed = book.book.displayMap
    // From the end of chapter one into the start of chapter two.
    let across = displayed.display(NSRange(location: NSMaxRange(one) - 4, length: 12))
    #expect(!view.canAddNote(displayedRange: across))
    // Inside one chapter, also when it takes in the trailing paragraph break of its own text.
    let inside = displayed.display(NSRange(location: two.location + 2, length: 6))
    #expect(view.canAddNote(displayedRange: inside))
    let wholeOne = displayed.display(one)
    #expect(view.canAddNote(displayedRange: wholeOne))
}

@MainActor
@Test func aSelectionInASeparatorOrAPlaceholderIsNotOfferedAsANote() throws {
    let book = try TestBook()
    let view = transcript(book)
    let separator = NSRange(location: NSMaxRange(book.range(of: book.one)), length: 1)
    #expect(!view.canAddNote(displayedRange: book.book.displayMap.display(separator)))

    let broken = UUID()
    let withPlaceholder = try BookText(chapters: [
        chapter(UUID(), [para("Before")]), BookChapter(entryID: broken, content: nil),
    ])
    let map = withPlaceholder.map
    let holder = TranscriptTextView(
        projection: withPlaceholder.projection, fontSize: 18, lineSpacing: 1.2, fontDesign: .standard,
        textOpacity: 1, highlightColor: .yellow, displayMap: withPlaceholder.displayMap, onWordTapped: { _ in },
        allowsNote: { map.chapterRange(of: $0) != nil })
    let hole = try #require(map.placeholderRange(of: broken))
    #expect(!holder.canAddNote(displayedRange: hole))
    #expect(!holder.canAddNote(displayedRange: NSRange(location: hole.location + 2, length: 4)))
}

@MainActor
@Test func aSelectionInAnImageLineIsNotOfferedAsANote() throws {
    let book = try TestBook()
    let view = transcript(book)
    let map = book.book.displayMap
    let plateAt = book.range(of: book.plate).location
    let insertion = try #require(map.insertions.first { $0.at == plateAt })
    let start = map.displayOffset(plateAt, isEnd: true)
    // The image line is display-only: it holds no projected text.
    #expect(!view.canAddNote(displayedRange: NSRange(location: start, length: insertion.length)))
}

@Test func theNoteRangeIsTheSelectionWithoutItsWhiteSpace() {
    let text = "  Hello there \n" as NSString
    #expect(
        TranscriptTextView.noteRange(in: text, range: NSRange(location: 0, length: text.length))
            == NSRange(location: 2, length: 11))
    #expect(TranscriptTextView.noteRange(in: text, range: NSRange(location: 13, length: 2)) == nil)
    #expect(TranscriptTextView.noteRange(in: text, range: NSRange(location: 10, length: 99)) == nil)
}

// MARK: - Where the view scrolls

private let word = NSRange(location: 40, length: 5)
private let note = NSRange(location: 10, length: 6)
private let place = NSRange(location: 200, length: 1)

@Test func theScrollTargetIsANavigationThenThePlaceThenTheWordWhileFollowing() {
    #expect(ScrollTarget.choose(navigation: note, place: place, word: word, following: true) == .navigation(note))
    #expect(ScrollTarget.choose(navigation: nil, place: place, word: word, following: true) == .place(place))
    #expect(ScrollTarget.choose(navigation: nil, place: nil, word: word, following: true) == .word(word))
    #expect(ScrollTarget.choose(navigation: nil, place: nil, word: nil, following: true) == nil)
}

@Test func theHighlightNeverMovesTheViewByItselfWhenNotFollowing() {
    #expect(ScrollTarget.choose(navigation: nil, place: nil, word: word, following: false) == nil)
    #expect(ScrollTarget.choose(navigation: note, place: nil, word: word, following: false) == .navigation(note))
    #expect(ScrollTarget.choose(navigation: nil, place: place, word: word, following: false) == .place(place))
}

/// What the render asks of the view, to compare with what today's reader did.
private struct Reveals {
    var calls: [(range: NSRange, reason: RevealReason)] = []
}

@MainActor
private func render(
    _ view: TranscriptTextView, into storage: NSTextStorage, coordinator: TranscriptTextView.Renderer,
    reveals: Reveals = Reveals()
) -> [(range: NSRange, reason: RevealReason)] {
    var found: [(range: NSRange, reason: RevealReason)] = []
    view.render(in: storage, coordinator: coordinator) { range, reason in found.append((range, reason)) }
    return found
}

@MainActor
private func oneEntry(
    activeRange: NSRange? = nil, noteID: Int = 0, noteRange: NSRange? = nil, restore: Int? = nil,
    text: String = String(repeating: "Alpha beta gamma delta. ", count: 40)
) throws -> TranscriptTextView {
    let projection = try TextProjection(
        text: text,
        blocks: [BlockRange(path: [0], kind: .paragraph, range: UTF16Range(location: 0, length: text.utf16.count))],
        inlines: [])
    return TranscriptTextView(
        projection: projection, activeRange: activeRange, noteNavigationID: noteID, fontSize: 18, lineSpacing: 1.2,
        fontDesign: .standard, textOpacity: 1, highlightColor: .yellow, noteNavigationRange: noteRange,
        onWordTapped: { _ in }, restoreOffset: restore)
}

@MainActor
@Test func todaysReaderRestoresItsPlaceOnTheFirstRenderAsAJump() throws {
    let storage = NSTextStorage()
    let first = try oneEntry(restore: 100)
    let coordinator = TranscriptTextView.Renderer(first)
    let found = render(first, into: storage, coordinator: coordinator)
    #expect(found.count == 1)
    #expect(found.first?.range == NSRange(location: 100, length: 1))
    #expect(found.first?.reason == .jump)
    // The next render of the same state reveals nothing.
    #expect(render(first, into: storage, coordinator: coordinator).isEmpty)
}

@MainActor
@Test func todaysReaderFollowsTheSpokenWordAndPausesForThreeSecondsAfterATouch() throws {
    let storage = NSTextStorage()
    let first = try oneEntry(restore: nil)
    let coordinator = TranscriptTextView.Renderer(first)
    _ = render(first, into: storage, coordinator: coordinator)

    let moved = try oneEntry(activeRange: word)
    let found = render(moved, into: storage, coordinator: coordinator)
    #expect(found.map(\.range) == [word])
    #expect(found.first?.reason == .follow)

    // A touch a moment ago: the word is highlighted, the view stays.
    coordinator.lastUserInteraction = Date()
    let next = try oneEntry(activeRange: NSRange(location: 60, length: 4))
    #expect(render(next, into: storage, coordinator: coordinator).isEmpty)
    #expect(coordinator.highlightedRange == NSRange(location: 60, length: 4))

    // Three seconds later it follows again.
    coordinator.lastUserInteraction = Date(timeIntervalSinceNow: -3.5)
    let later = try oneEntry(activeRange: NSRange(location: 80, length: 4))
    #expect(render(later, into: storage, coordinator: coordinator).map(\.range) == [NSRange(location: 80, length: 4)])

    // A finger down pauses it as well.
    coordinator.isInteracting = true
    let touching = try oneEntry(activeRange: NSRange(location: 90, length: 4))
    #expect(render(touching, into: storage, coordinator: coordinator).isEmpty)
}

@MainActor
@Test func aPlaceJustOpenedHoldsForThreeSecondsAndGoingBackToTheWordIsReportedOnce() async throws {
    let storage = NSTextStorage()
    var returns = 0
    func view(_ location: Int) throws -> TranscriptTextView {
        var view = try oneEntry(activeRange: NSRange(location: location, length: 4), noteID: 1, noteRange: note)
        view.onReturnedToWord = { returns += 1 }
        return view
    }
    let first = try view(60)
    let coordinator = TranscriptTextView.Renderer(first)
    #expect(render(first, into: storage, coordinator: coordinator).map(\.range) == [note])
    #expect(render(try view(80), into: storage, coordinator: coordinator).isEmpty)

    coordinator.lastUserInteraction = Date(timeIntervalSinceNow: -3.5)
    #expect(render(try view(90), into: storage, coordinator: coordinator).count == 1)
    #expect(render(try view(100), into: storage, coordinator: coordinator).count == 1)
    for _ in 0..<20 where returns == 0 { try await Task.sleep(for: .milliseconds(10)) }
    try await Task.sleep(for: .milliseconds(20))
    #expect(returns == 1)
}

/// A rendered view on the spoken word whose hold is short, and the ranges it went back to.
@MainActor
private func returningView(active: NSRange? = word) throws -> (
    view: TranscriptTextView, coordinator: TranscriptTextView.Renderer, storage: NSTextStorage, returns: Returns
) {
    let storage = NSTextStorage()
    let view = try oneEntry(activeRange: active)
    let coordinator = TranscriptTextView.Renderer(view)
    coordinator.holdSeconds = 0.1
    let returns = Returns()
    coordinator.reveal = {
        returns.ranges.append($0)
        return true
    }
    _ = render(view, into: storage, coordinator: coordinator)
    return (view, coordinator, storage, returns)
}

@MainActor private final class Returns {
    var ranges: [NSRange] = []

    /// The main actor is busy while the suites run in parallel.
    func wait() async throws {
        for _ in 0..<500 where ranges.isEmpty { try await Task.sleep(for: .milliseconds(20)) }
    }
}

@MainActor
@Test func theViewReturnsOnceAfterTheHoldAndATouchStartsItAgain() async throws {
    let (_, coordinator, _, returns) = try returningView()
    #expect(coordinator.returning == nil)

    coordinator.lastUserInteraction = Date()
    let first = try #require(coordinator.returning?.due)
    coordinator.lastUserInteraction = Date(timeIntervalSinceNow: 0.1)
    #expect(try #require(coordinator.returning?.due) > first)
    try await returns.wait()
    try await Task.sleep(for: .milliseconds(100))
    #expect(returns.ranges == [word])
    #expect(coordinator.returning == nil)
}

@MainActor
@Test func aSelectionOrAFingerHoldsTheViewWithoutWaitingAndTheHoldStartsWhenItEnds() async throws {
    let (_, coordinator, _, returns) = try returningView()
    coordinator.lastUserInteraction = Date()
    coordinator.hasSelection = true
    #expect(coordinator.returning == nil)
    try await Task.sleep(for: .milliseconds(200))
    #expect(returns.ranges.isEmpty)

    coordinator.isInteracting = true
    coordinator.hasSelection = false
    #expect(coordinator.returning == nil)
    coordinator.isInteracting = false
    #expect(coordinator.returning != nil)
    try await returns.wait()
    #expect(returns.ranges == [word])
}

@MainActor
@Test func readingOnAfterThePauseTakesNothingBack() async throws {
    let (start, coordinator, storage, returns) = try returningView()
    coordinator.lastUserInteraction = Date()
    #expect(coordinator.returning != nil)

    var view = start
    view.following = false
    // The paused audio went to the word read to: it is highlighted, and the text stays.
    view.activeRange = NSRange(location: 60, length: 4)
    #expect(render(view, into: storage, coordinator: coordinator).isEmpty)
    #expect(coordinator.highlightedRange == view.activeRange)
    #expect(coordinator.returning == nil)
    try await Task.sleep(for: .milliseconds(200))
    #expect(returns.ranges.isEmpty)
}

@MainActor
@Test func aChapterEnteredWithoutAWordIsFollowedOnlyWhenTheUserLeavesTheTextAlone() async throws {
    let (start, coordinator, storage, returns) = try returningView(active: nil)
    coordinator.isInteracting = true
    var view = start
    view.followRange = place
    #expect(render(view, into: storage, coordinator: coordinator).isEmpty)
    #expect(coordinator.returning == nil)

    coordinator.isInteracting = false
    try await returns.wait()
    #expect(returns.ranges == [place])
}

@MainActor
@Test func goingToTheSpokenWordDoesNotHoldTheNextOne() throws {
    let storage = NSTextStorage()
    let first = try oneEntry()
    let coordinator = TranscriptTextView.Renderer(first)
    _ = render(first, into: storage, coordinator: coordinator)
    coordinator.lastUserInteraction = Date()

    let sought = try oneEntry(activeRange: word, noteID: 1, noteRange: word)
    #expect(render(sought, into: storage, coordinator: coordinator).map(\.range) == [word])
    let next = NSRange(location: 60, length: 4)
    let again = try oneEntry(activeRange: next, noteID: 1, noteRange: word)
    #expect(render(again, into: storage, coordinator: coordinator).map(\.range) == [next])
}

@MainActor
@Test func todaysReaderGoesToANoteEvenWhileTheUserIsTouchingTheText() throws {
    let storage = NSTextStorage()
    let first = try oneEntry()
    let coordinator = TranscriptTextView.Renderer(first)
    _ = render(first, into: storage, coordinator: coordinator)
    coordinator.lastUserInteraction = Date()
    coordinator.isInteracting = true

    // The note is shown as the active word, as `viewModel.show` does for a chapter with audio.
    let toNote = try oneEntry(activeRange: note, noteID: 1, noteRange: note)
    let found = render(toNote, into: storage, coordinator: coordinator)
    #expect(found.map(\.range) == [note])
    #expect(found.first?.reason == .jump)

    // Without audio there is no active word: the note itself is the target.
    let again = try oneEntry(noteID: 2, noteRange: NSRange(location: 300, length: 5))
    #expect(render(again, into: storage, coordinator: coordinator).map(\.range) == [NSRange(location: 300, length: 5)])
}

@MainActor
@Test func theReaderWithoutFollowingHighlightsTheWordAndStaysWhereItIs() throws {
    let storage = NSTextStorage()
    var first = try oneEntry()
    first.following = false
    let coordinator = TranscriptTextView.Renderer(first)
    _ = render(first, into: storage, coordinator: coordinator)

    var moved = try oneEntry(activeRange: word)
    moved.following = false
    #expect(render(moved, into: storage, coordinator: coordinator).isEmpty)
    #expect(coordinator.highlightedRange == word)

    // A navigation still goes, and does not depend on the highlight.
    var navigated = try oneEntry(activeRange: word, noteID: 1, noteRange: note)
    navigated.following = false
    #expect(render(navigated, into: storage, coordinator: coordinator).map(\.range) == [note])
}

@MainActor
@Test func theOpeningPlaceBeatsTheWordAndIsRevealedWhateverTheTouchState() throws {
    let storage = NSTextStorage()
    var view = try oneEntry(activeRange: word, restore: 100)
    view.following = false
    let coordinator = TranscriptTextView.Renderer(view)
    coordinator.isInteracting = true
    let found = render(view, into: storage, coordinator: coordinator)
    #expect(found.map(\.range) == [NSRange(location: 100, length: 1)])
}

@MainActor
@Test func rangesAreRevealedInDisplayedCoordinatesOfTheGivenDisplayMap() throws {
    let book = try TestBook()
    let storage = NSTextStorage()
    var view = transcript(book)
    view.restoreOffset = book.range(of: book.plate).location + 1
    let coordinator = TranscriptTextView.Renderer(view)
    let found = render(view, into: storage, coordinator: coordinator)
    #expect(
        storage.string == book.book.displayMap.decorate(NSAttributedString(string: book.book.projection.text)).string)
    let shown = book.book.displayMap.displayOffset(view.restoreOffset!)
    #expect(found.map(\.range) == [NSRange(location: shown, length: 1)])
}

@MainActor
@Test func aChangedDisplayMapRebuildsTheText() throws {
    let book = try TestBook()
    let storage = NSTextStorage()
    let view = transcript(book)
    let coordinator = TranscriptTextView.Renderer(view)
    _ = render(view, into: storage, coordinator: coordinator)
    var plain = view
    plain.displayMap = DisplayMap(textLength: book.book.projection.text.utf16.count)
    _ = render(plain, into: storage, coordinator: coordinator)
    #expect(storage.string == book.book.projection.text)
}

private func bookWithAnAsideBetweenChapters() -> TestEPUB {
    var epub = TestEPUB()
    epub.chapter("one.xhtml", "<h1>One</h1><p>First chapter.</p>")
    epub.chapter(
        "aside.xhtml",
        "<h1>Aside</h1><p>Appendix text.</p><aside epub:type=\"footnote\" id=\"a1\"><p>Aside note text.</p></aside>",
        linear: false)
    epub.chapter(
        "two.xhtml",
        "<h1>Two</h1><p>Second chapter<a epub:type=\"noteref\" href=\"aside.xhtml#a1\">1</a>.</p>")
    return epub
}

@MainActor
@Test func readingOrderExcludesAuxiliaryChapters() async throws {
    let library = try ImportedLibrary()
    defer { library.cleanUp() }
    let folder = try await library.importBook(bookWithAnAsideBetweenChapters())
    let order = BookTextBuilder.readingOrder(of: folder)
    let aside = try #require(folder.entries.first { !$0.isPrimary })
    #expect(order.count == 2 && !order.contains { $0.id == aside.id })

}

@MainActor
@Test func openingAnAuxiliaryChapterChangesNeitherTheResumePlaceNorItsReadingPlace() async throws {
    let library = try ImportedLibrary()
    defer { library.cleanUp() }
    let folder = try await library.importBook(bookWithAnAsideBetweenChapters())
    let aside = try #require(folder.entries.first { !$0.isPrimary })
    let first = try #require(BookTextBuilder.readingOrder(of: folder).first)
    folder.setReadingPlace(chapter: first, offset: 0)
    let before = (folder.readingPlace, aside.readingPlace, aside.position)

    // What the sheet and the screen show.
    #expect(aside.readerKind == .sheet)
    #expect(AuxiliaryChapterText.text(of: aside).contains("Appendix text."))

    #expect(folder.readingPlace == before.0)
    #expect(aside.readingPlace == before.1)
    #expect(aside.position == before.2)
    // The reading place never points into it, so Resume never leads there.
    folder.setReadingPlace(chapter: aside, offset: 0)
    #expect(folder.readingPlace == before.0)
    #expect(folder.resumeEntry?.id == first.id)
}

@MainActor
@Test func aNoteReferenceIntoAChapterOutsideTheScrollOpensItsText() async throws {
    let library = try ImportedLibrary()
    defer { library.cleanUp() }
    let folder = try await library.importBook(bookWithAnAsideBetweenChapters())
    let order = BookTextBuilder.readingOrder(of: folder)
    let book = try await BookTextBuilder.bookText(for: folder, cache: BookTextCache())
    let two = try #require(order.last)
    // The target is not in the book text, the reference is.
    #expect(!book.projection.text.contains("Aside note text."))
    let inline = try #require(two.projection.inlines.first { $0.kind == .noteRef })
    let place = try #require(book.map.bookOffset(chapter: two.id, offset: inline.range.location))
    let found = try #require(book.map.chapterPlace(atCharacter: place))
    let tapped = try #require(TappedNoteReference(at: found.offset, in: two))
    let document = try two.chapterDocument()
    #expect(
        NoteReferenceText.resolve(tapped.reference, in: document, context: library.context) == "Aside note text.")
}
