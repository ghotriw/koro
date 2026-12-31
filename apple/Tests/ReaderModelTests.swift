import KoroBindings
import SwiftUI
import Testing

@testable import Koro

/// What a user does with an open text while the core or the making of the text takes its time.
@MainActor @Suite(.timeLimit(.minutes(1))) struct ReaderModelTests {
    let core = FakeCore()
    let player = FakePlayer()
    let library: LibraryModel
    let window = WindowModel()
    let builds = Calls<ReaderStyle, Void> { _ in }
    let openURL = OpenURLAction { _ in .handled }

    init() {
        library = LibraryModel(core, player: player, sound: FakeSound())
        library.use(window)
    }

    private func reader(_ place: Opening.Place = .saved) -> ReaderModel {
        ReaderModel(Opening(id: "book", isBook: true, place: place), library: library, window: window) { [builds] in
            try! builds.call($2)
            return ShownText($0, images: $1, style: $2)
        }
    }

    private func openedEntry() async -> ReaderModel {
        let model = ReaderModel(Opening(id: "a", isBook: false), library: library, window: window) { [builds] in
            try! builds.call($2)
            return ShownText($0, images: $1, style: $2)
        }
        await model.open(style: ReaderStyle())
        return model
    }

    private func opened() async -> ReaderModel {
        let model = reader()
        await model.open(style: ReaderStyle())
        return model
    }

    private func style(_ size: Double) -> ReaderStyle { ReaderStyle(size: size) }

    /// What the reader told the player so far, but for being opened and closed.
    private func told() async -> [ReaderEvent] {
        await library.player.settle()
        return player.read
    }

    // MARK: - Notes

    @Test func notesReadEarlierDoNotReplaceLaterOnes() async {
        let model = await opened()
        core.noteCalls.hold()
        let first = Task { await model.loadNotes() }
        let old = await core.noteCalls.next()
        let second = Task { await model.loadNotes() }
        let new = await core.noteCalls.next()

        new.answer([.sample(5, 7)])
        await second.value
        #expect(model.notes == [NSRange(location: 5, length: 2)])
        old.answer([.sample(0, 3)])
        await first.value
        #expect(model.notes == [NSRange(location: 5, length: 2)])
    }

    @Test func anErrorOfNotesReadEarlierIsNotSaid() async {
        let model = await opened()
        core.noteCalls.hold()
        let first = Task { await model.loadNotes() }
        let old = await core.noteCalls.next()
        let second = Task { await model.loadNotes() }
        let new = await core.noteCalls.next()
        new.answer([.sample(5, 7)])
        await second.value
        old.fail(Broken())
        await first.value
        #expect(window.problem == nil)
        #expect(model.notes == [NSRange(location: 5, length: 2)])
    }

    @Test func notesStayAfterAnError() async {
        core.noteCalls.answer { _ in [.sample(0, 3)] }
        let model = await opened()
        core.noteCalls.answer { _ in throw Broken() }
        await model.loadNotes()
        #expect(model.notes == [NSRange(location: 0, length: 3)])
        #expect(window.problem == "Broken")
    }

    /// They are read apart from the text, which can be the one before an edit.
    @Test func notesOfAnotherTextAreNotUnderlined() async {
        core.noteCalls.answer { _ in [.sample(0, 3), .sample(4, 6, text: "edited")] }
        let model = await opened()
        #expect(model.notes == [NSRange(location: 0, length: 3)])
    }

    // MARK: - Links

    @Test func aSecondTapDoesNotLoseTheWayBack() async {
        let model = await opened()
        model.read(to: 2)
        core.targetCalls.hold()
        let first = Task { await model.tap(3, openURL: openURL) }
        let call = await core.targetCalls.next()
        // Were it followed too, it would come first.
        core.targetCalls.answer { _ in .place(ReadingPlace(entry: "a", offset: 8)) }
        await model.tap(3, openURL: openURL)
        call.answer(.place(ReadingPlace(entry: "b", offset: 4)))
        await first.value

        #expect(core.targetCalls.asked == [3])
        #expect(model.jump.offset == 15)
        #expect(model.origin == 2)
        model.goBack()
        #expect(model.jump.offset == 2)
        #expect(model.origin == nil)
    }

    @Test func dismissingTheWayBackLeavesTheReaderAtTheLinkTarget() async {
        let model = await opened()
        model.read(to: 2)
        core.targetCalls.answer { _ in .place(ReadingPlace(entry: "b", offset: 4)) }
        await model.tap(3, openURL: openURL)
        #expect(model.origin == 2)
        model.dismissReturn()
        #expect(model.origin == nil)
        #expect(model.jump.offset == 15)

        core.targetCalls.answer { _ in .place(ReadingPlace(entry: "a", offset: 8)) }
        await model.tap(3, openURL: openURL)
        #expect(model.origin == 15)
    }

    @Test func aLinkWorksAgainAfterAnError() async {
        let model = await opened()
        core.targetCalls.answer { _ in throw Broken() }
        await model.tap(3, openURL: openURL)
        #expect(window.problem == "Broken")
        core.targetCalls.answer { _ in .place(ReadingPlace(entry: "b", offset: 4)) }
        await model.tap(3, openURL: openURL)
        #expect(model.jump.offset == 15)
    }

    @Test func aLinkIsNoReadingUntilTheUserReadsOn() async {
        let model = await opened()
        core.targetCalls.answer { _ in .place(ReadingPlace(entry: "b", offset: 4)) }
        await model.tap(3, openURL: openURL)
        #expect(await told() == [.linkFollowed])
        model.read(to: 16)
        #expect(await told() == [.linkFollowed, .readTo(.sample("b", 5))])
    }

    // MARK: - Style

    @Test func preparedPreviewCanReplaceFallbackWithoutWritingPreferences() {
        let requested = ReaderStyle(family: .charter)
        var draft = ReaderStyleDraft(requested)
        #expect(draft.preparedStyle(for: requested) == nil)
        draft.prepared = .charter
        #expect(draft.preference == nil)
        #expect(draft.preparedStyle(for: requested) == requested)

        // Another window may have selected a different font while the sheet was open.
        #expect(draft.preparedStyle(for: ReaderStyle(family: .avenir)) == nil)
        draft.value.size = 24
        #expect(draft.preference == draft.value)
        #expect(draft.preparedStyle(for: requested) == draft.value)

        draft.cancel()
        #expect(draft.preference == nil)
        #expect(draft.preparedStyle(for: requested) == nil)
    }

    @Test func styleSampleUsesWholeCharactersAtBothEnds() {
        #expect(ReaderStyle.sample("A 📖 book", at: 3) == "📖 book")
        #expect(ReaderStyle.sample("Last line", at: 9) == "Last line")
        let long = String(repeating: "a", count: 1023)
        #expect(ReaderStyle.sample(long + "📖", at: 0) == long)
    }

    @Test func oneTextIsMadeAtATimeAndTheLastStyleIsShown() async {
        let model = await opened()
        let jumps = model.jump.number
        builds.hold()
        let first = Task { await model.restyle(style(20)) }
        let build = await builds.next()
        builds.answer { _ in }
        // Each runs at once up to where it waits.
        let others = [21.0, 22, 23].map { size in Task.immediate { await model.restyle(style(size)) } }
        build.answer(())
        await first.value
        for other in others { await other.value }

        #expect(builds.asked.map(\.size) == [ReaderStyle().size, 20, 23])
        #expect(model.shown?.style.size == 23)
        #expect(model.jump.number == jumps + 1)
    }

    @Test func aStyleChosenWhileTheTextIsMadeIsTaken() async {
        let model = reader()
        builds.hold()
        let opening = Task { await model.open(style: ReaderStyle()) }
        let build = await builds.next()
        builds.answer { _ in }
        await model.restyle(style(30))
        build.answer(())
        await opening.value
        #expect(model.shown?.style.size == 30)
    }

    @Test func aStyleChosenWhileAChangedTextIsMadeWaitsForIt() async {
        let model = await openedEntry()
        core.entryCalls.answer { .sample($0, source: "2") }
        core.textCalls.answer { _ in .changed }
        builds.hold()
        let refresh = Task { await model.refreshEntry() }
        let build = await builds.next()
        builds.answer { _ in }
        let restyle = Task.immediate { await model.restyle(style(30)) }
        #expect(builds.asked.map(\.size) == [ReaderStyle().size, ReaderStyle().size])
        build.answer(())
        await refresh.value
        await restyle.value
        // The old text was not made in the new style.
        #expect(builds.asked.map(\.size) == [ReaderStyle().size, ReaderStyle().size, 30])
        #expect(model.shown?.source == .changed)
        #expect(model.shown?.style.size == 30)
        #expect(model.entry?.sourceHash == "2")
    }

    @Test func aTextThatChangesWhileAStyleIsMadeComesAfterIt() async {
        let model = await openedEntry()
        core.entryCalls.answer { .sample($0, source: "2") }
        core.textCalls.answer { _ in .changed }
        builds.hold()
        let restyle = Task { await model.restyle(style(30)) }
        let build = await builds.next()
        builds.answer { _ in }
        let refresh = Task { await model.refreshEntry() }
        build.answer(())
        await restyle.value
        await refresh.value
        #expect(builds.asked.map(\.size) == [ReaderStyle().size, 30, 30])
        #expect(model.shown?.source == .changed)
        #expect(model.shown?.style.size == 30)
    }

    // MARK: - Places and errors

    @Test func aTextIsOpenedAgainAfterAnError() async {
        core.textCalls.answer { _ in throw Broken() }
        let model = await opened()
        #expect(model.failure == "Broken")
        #expect(!model.isGone)
        // Its notes can be read all the same.
        #expect(model.book == "book")
        core.textCalls.answer { _ in .sample }
        await model.open(style: ReaderStyle())
        #expect(model.failure == nil)
        #expect(model.shown != nil)
    }

    @Test func aDeletedTextIsLeft() async {
        core.textCalls.answer { _ in throw LibraryError.FolderDeleted }
        let model = await opened()
        #expect(model.isGone)
        #expect(model.failure == nil)
    }

    /// Whether the later read of the entry stays, whatever comes of the earlier one.
    @Test(arguments: [false, true]) func anEntryReadEarlierDoesNotReplaceALaterOne(fails: Bool) async {
        let model = await openedEntry()
        core.entryCalls.hold()
        let first = Task { await model.refreshEntry() }
        let old = await core.entryCalls.next()
        let second = Task { await model.refreshEntry() }
        let new = await core.entryCalls.next()
        new.answer(.sample("a", source: "3"))
        // It is read again together with its text.
        await core.entryCalls.next().answer(.sample("a", source: "3"))
        await second.value
        if fails { old.fail(Broken()) } else { old.answer(.sample("a", source: "2")) }
        await first.value
        #expect(model.entry?.sourceHash == "3")
        #expect(window.problem == nil)
    }
}
