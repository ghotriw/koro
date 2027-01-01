import Foundation
import KoroBindings
import Testing

@testable import Koro

@MainActor @Suite(.timeLimit(.minutes(1))) struct PlayerModelTests {
    let core = FakeCore()
    let player = FakePlayer()
    let sound = FakeSound()
    let window = WindowModel()
    let library: LibraryModel

    init() {
        library = LibraryModel(core, player: player, sound: sound)
        library.use(window)
    }

    private func answer(_ commands: [PlayerCommand] = [], _ shown: PlayerShown? = nil, stores: Bool = false) {
        player.calls.answer { _ in PlayerAnswer(commands: commands, shown: shown, stores: stores, wantsSpeech: false) }
    }

    /// The core answers the next event with this.
    private func show(_ shown: PlayerShown) async {
        answer([], shown)
        library.player.send(.cameToFront)
        await library.player.settle()
        answer()
    }

    private func opened(_ place: Opening.Place = .saved) async -> ReaderModel {
        let model = ReaderModel(Opening(id: "book", isBook: true, place: place), library: library, window: window)
        await model.open(style: ReaderStyle())
        await library.player.settle()
        return model
    }

    private func reader(_ model: ReaderModel, _ entry: String = "a", follows: Bool = true, isAway: Bool = false, along: SpokenWord? = nil,
        go: ReaderMove? = nil
    ) -> ShownReader {
        ShownReader(
            reader: model.playback.id, follows: follows, isAway: isAway, entry: entry, controlsSound: true, isWanted: true,
            hasAudio: true, canSkip: true, canGoNext: true, canGoPrevious: false, seconds: 0, duration: 10, share: 0, along: along,
            go: go)
    }

    private func word(_ entry: String, _ start: UInt32, _ end: UInt32, text: String? = nil) -> SpokenWord {
        SpokenWord(entry: entry, start: start, end: end, text: TextIdentity(version: 1, hash: text ?? entry))
    }

    @Test func eventsAndCommandsKeepTheirOrder() async {
        player.calls.answer { event in
            guard case .sound(let number, _) = event else { return PlayerAnswer(commands: [], shown: nil, stores: false, wantsSpeech: false) }
            return PlayerAnswer(commands: [PlayerCommand(number: number, action: .start)], shown: nil, stores: false, wantsSpeech: false)
        }
        for number in 1...100 as ClosedRange<UInt64> { sound.report(number, .ended) }
        await library.player.settle()
        #expect(sound.commands.map(\.number) == Array(1...100))
    }

    @Test func aFailureToStoreIsSaidAndStoringGoesOn() async throws {
        // The launch has an answer of its own.
        await library.player.settle()
        player.storeCalls.answer { _ in throw Broken() }
        answer(stores: true)
        library.player.send(.cameToFront)
        #expect(await appears { window.problem } == "Broken")
        player.storeCalls.answer { _ in }
        library.player.send(.cameToFront)
        await library.player.settle()
        try await library.inOrder { _ in }
        #expect(player.storeCalls.asked.count == 2)
    }

    @Test func theAppLeavesOnceAllIsStored() async {
        await library.leave(.quitting)
        #expect(player.calls.asked.last == .quitting)
        #expect(player.storeCalls.asked.count == 1)
    }

    /// Play starts at the place that is shown, which the text view tells only once the text is still.
    @Test func aPlaceComesBeforeTheButton() async {
        let model = await opened()
        model.playback.tellPlace = { model.read(to: 15) }
        library.player.press(.play, from: .miniPlayer)
        await library.player.settle()
        #expect(player.calls.asked.suffix(2) == [
            .reader(reader: model.playback.id, event: .readTo(.sample("b", 4))), .button(from: .miniPlayer, button: .play),
        ])
    }

    /// Else the place would come after the word, and a chapter that waits for its audio would start there.
    @Test func aPlaceComesBeforeTheTap() async {
        let model = await opened()
        model.playback.tellPlace = { model.read(to: 15) }
        await model.tap(13, openURL: .init { _ in .handled })
        await library.player.settle()
        #expect(player.read == [.readTo(.sample("b", 4)), .wordTapped(.sample("b", 2))])
    }

    @Test func aTextIsOpenedAfterWhatWasReadInAnother() async {
        let other = await opened()
        other.playback.tellPlace = { other.read(to: 3) }
        player.calls.hold()
        let model = ReaderModel(Opening(id: "book", isBook: true), library: library, window: window)
        let opening = Task { await model.open(style: ReaderStyle()) }
        let call = await player.calls.next()
        #expect(call.asked == .reader(reader: other.playback.id, event: .readTo(.sample("a", 3))))
        #expect(core.textCalls.asked.count == 1)
        answer()
        call.answer(PlayerAnswer(commands: [], shown: nil, stores: false, wantsSpeech: false))
        await opening.value
        #expect(core.textCalls.asked.count == 2)
    }

    @Test func aReaderTellsHowItWasOpenedAndThatItIsClosed() async {
        var model: ReaderModel? = await opened(.chapter("a"))
        let id = model!.playback.id
        #expect(player.calls.asked.contains(.reader(reader: id, event: .opened(book: "book", place: .sample("a", 0), isChosen: true))))
        model = nil
        await library.player.settle()
        #expect(player.calls.asked.last == .reader(reader: id, event: .closed))
        _ = model
    }

    @Test func aNoteIsAPlaceTheUserChose() async {
        let model = await opened(.offset(entry: "b", 4, in: TextIdentity(version: 1, hash: "b")))
        #expect(player.read == [.placeChosen(.sample("b", 4))])
        model.choose(entry: "a", 0, isChapter: true)
        await library.player.settle()
        #expect(player.read.last == .chapterOpened(.sample("a", 0)))
    }

    /// The text was edited after the note was read.
    @Test func thePlaceOfANoteInAnotherTextIsNotTaken() async {
        let before = TextIdentity(version: 1, hash: "before")
        let model = await opened(.offset(entry: "b", 4, in: before))
        #expect(player.read.isEmpty && model.jump.offset == 11)
        #expect(player.calls.asked.contains(
            .reader(reader: model.playback.id, event: .opened(book: "book", place: .sample("b", 0), isChosen: true))))
        model.choose(entry: "b", 4, in: before)
        model.choose(entry: "b", 4, in: TextIdentity(version: 1, hash: "b"))
        await library.player.settle()
        #expect(player.read == [.chapterOpened(.sample("b", 0)), .placeChosen(.sample("b", 4))])
    }

    @Test func aTapThatIsNoLinkPlays() async {
        let model = await opened()
        await model.tap(13, openURL: .init { _ in .handled })
        await library.player.settle()
        #expect(player.read == [.wordTapped(.sample("b", 2))])
    }

    /// The core says where, also when no word is spoken.
    @Test func theTextGoesWhereTheCoreSays() async {
        let model = await opened()
        await show(.sample("b", readers: [reader(model, "b", along: word("b", 2, 4))], word: word("b", 2, 4)))
        #expect(model.word == NSRange(location: 13, length: 2))
        #expect(model.follow == model.word)
        #expect(model.chapter?.entry == "b")
        await show(.sample("a", readers: [reader(model, "a", along: word("a", 0, 1))]))
        #expect(model.word == nil)
        #expect(model.follow == NSRange(location: 0, length: 1))
        #expect(model.chapter?.entry == "a")
        await show(.sample("a", readers: [reader(model, "a", follows: false)], word: word("a", 5, 7)))
        #expect(model.word == NSRange(location: 5, length: 2))
        #expect(model.follow == nil)
        await show(.sample("a", readers: [reader(model, "a", along: word("a", 5, 7, text: "edited"))]))
        #expect(model.follow == nil)
    }

    @Test func aReaderThatOpensOnAnUnreadableChapterIsKnownLater() async {
        core.textCalls.answer { _ in
            var text = ReadingText.sample
            text.chapters[0].text = nil
            return text
        }
        let model = await opened()
        model.read(to: 3)
        await library.player.settle()
        func told() -> [ReaderEvent] { player.calls.asked.compactMap { if case .reader(_, let event) = $0 { event } else { nil } } }
        #expect(told().isEmpty)
        model.read(to: 15)
        model.read(to: 16)
        await library.player.settle()
        #expect(told() == [
            .opened(book: "book", place: .sample("b", 4), isChosen: true), .readTo(.sample("b", 4)), .readTo(.sample("b", 5)),
        ])
    }

    /// Next asks first, and a tap can be on no word.
    @Test func theWayBackStaysUntilThePlayerGoesOn() async {
        core.targetCalls.answer { $0 == 3 ? .place(ReadingPlace(entry: "b", offset: 4)) : nil }
        let model = await opened()
        await show(.sample("a", readers: [reader(model)]))
        await model.tap(3, openURL: .init { _ in .handled })
        await show(.sample("a", readers: [reader(model, isAway: true)]))
        model.playback.press(.next)
        await model.tap(12, openURL: .init { _ in .handled })
        await show(.sample("a", readers: [reader(model, isAway: true)], word: word("a", 5, 7)))
        #expect(model.origin == 0)
        await show(.sample("b", readers: [reader(model, "b")]))
        #expect(model.origin == nil)
    }

    /// The user reads on, and can still go back.
    @Test func theWayBackStaysWhileTheUserReads() async {
        core.targetCalls.answer { _ in .place(ReadingPlace(entry: "b", offset: 4)) }
        let model = await opened()
        await model.tap(3, openURL: .init { _ in .handled })
        await show(.sample("a", readers: [reader(model, isAway: true)], isWanted: false))
        await show(.sample("a", readers: [reader(model, "b", follows: false)], isWanted: false))
        #expect(model.origin == 0)
    }

    /// The slider of a text without audio is a place the user chose, also after a link.
    @Test func thePlayerSendsAReaderThatIsAwayAndItsWayBackStays() async {
        core.targetCalls.answer { _ in .place(ReadingPlace(entry: "b", offset: 4)) }
        let model = await opened()
        await model.tap(3, openURL: .init { _ in .handled })
        for (number, isAway) in [(7, true), (8, false)] {
            let go = ReaderMove(number: UInt64(number), place: .sample("b", 6))
            await show(.sample("a", readers: [reader(model, "b", follows: false, isAway: isAway, go: go)]))
            #expect(model.jump.offset == 17)
            #expect((model.origin != nil) == isAway)
        }
    }

    @Test func aWordOfAnotherTextIsNotShown() async {
        let model = await opened()
        await show(.sample("a", readers: [reader(model)], word: word("a", 2, 4, text: "edited")))
        #expect(model.word == nil)
    }

    @Test func thePlayerSendsTheTextOnce() async {
        let model = await opened()
        let jumps = model.jump.number
        let go = ReaderMove(number: 7, place: .sample("b", 4))
        await show(.sample("b", readers: [reader(model, "b", go: go)], isWanted: false))
        #expect(model.jump.offset == 15)
        await show(.sample("b", readers: [reader(model, "b", go: go)], word: word("b", 4, 5), isWanted: false))
        #expect(model.jump.number == jumps + 1)
    }

    @Test func theCoreDecidesWhatTheWayBackIs() async {
        core.targetCalls.answer { _ in .place(ReadingPlace(entry: "b", offset: 4)) }
        let model = await opened()
        await model.tap(3, openURL: .init { _ in .handled })
        await show(.sample("a", readers: [reader(model, isAway: true)]))
        #expect(model.follow == nil)
        // The core knows whether the user has read on, also when its answer is still to come.
        model.read(to: 16)
        model.goBack()
        await library.player.settle()
        #expect(player.read == [.linkFollowed, .readTo(.sample("b", 5)), .wentBack(.sample("a", 0))])
        #expect(model.origin == nil && model.jump.offset == 0)
    }

    @Test(arguments: [false, true])
    func theCoreDecidesWhetherReturningToAnIntermediateLinkCountsAsReading(readOn: Bool) async {
        core.targetCalls.answer { .place($0 == 3 ? ReadingPlace(entry: "b", offset: 4) : ReadingPlace(entry: "a", offset: 8)) }
        let model = await opened()
        await model.tap(3, openURL: .init { _ in .handled })
        await show(.sample("a", readers: [reader(model, follows: false, isAway: true)], isWanted: false))
        model.dismissReturn()
        await model.tap(16, openURL: .init { _ in .handled })
        if readOn {
            // The scroll is still pending when the user presses Back.
            model.playback.tellPlace = {
                model.playback.tellPlace = {}
                #expect(model.jump.offset == 8)
                model.read(to: 9)
            }
        }
        model.goBack()
        await library.player.settle()
        #expect(model.jump.offset == 15 && model.origin == nil)
        var expected: [ReaderEvent] = [.linkFollowed, .linkFollowed]
        if readOn { expected.append(.readTo(.sample("a", 9))) }
        expected.append(.returnedToLink(.sample("b", 4)))
        #expect(player.read == expected)
    }

    /// The place before the first of them is the one the player still has, until the user reads on.
    @Test func linksOneAfterTheOtherLeadBackToTheFirst() async {
        core.targetCalls.answer { .place($0 == 3 ? ReadingPlace(entry: "b", offset: 4) : ReadingPlace(entry: "a", offset: 8)) }
        let model = await opened()
        model.read(to: 2)
        await model.tap(3, openURL: .init { _ in .handled })
        await show(.sample("a", readers: [reader(model, isAway: true)]))
        await model.tap(16, openURL: .init { _ in .handled })
        #expect(model.jump.offset == 8 && model.origin == 2)
        // What the user has just read comes first, and the answer to it is waited for.
        model.playback.tellPlace = {
            model.playback.tellPlace = {}
            answer([], .sample("a", readers: [reader(model, follows: false)], isWanted: false))
            model.read(to: 6)
        }
        await model.tap(3, openURL: .init { _ in .handled })
        #expect(model.jump.offset == 15 && model.origin == 6)
    }

    @Test func aTapInAReadableChapterMakesTheReaderKnown() async {
        core.textCalls.answer { _ in
            var text = ReadingText.sample
            text.chapters[0].text = nil
            return text
        }
        let model = await opened()
        await model.tap(13, openURL: .init { _ in .handled })
        await library.player.settle()
        let id = model.playback.id
        #expect(player.calls.asked.suffix(2) == [
            .reader(reader: id, event: .opened(book: "book", place: .sample("b", 2), isChosen: true)),
            .reader(reader: id, event: .wordTapped(.sample("b", 2))),
        ])
    }

    @Test func whatWasPassedOverIsSaidWhateverPlays() {
        var held = PlayerModel.Held(state: .playing)
        #expect(held.messages(offeringVoices: false).isEmpty)
        held.skipped = "Broken"
        #expect(held.messages(offeringVoices: false).map(\.text) == ["Skipped “Broken”: the audio can't be played"])
        held.state = .waiting(.model)
        #expect(held.messages(offeringVoices: true).map(\.text) == ["Skipped “Broken”: the audio can't be played"])
        #expect(held.messages(offeringVoices: false).count == 2)
        held.state = .failed(.unplayable)
        #expect(held.messages(offeringVoices: false).map(\.isFailure) == [true, false])
    }

    /// While the sound plays on, the core takes no other place from a reader that is away.
    @Test func theWayBackStaysWhenAChapterIsChosenWhileTheSoundPlays() async {
        core.targetCalls.answer { _ in .place(ReadingPlace(entry: "b", offset: 4)) }
        let model = await opened()
        for isAway in [true, false] {
            await model.tap(3, openURL: .init { _ in .handled })
            answer([], .sample("a", readers: [reader(model, follows: isAway, isAway: isAway)], isWanted: isAway))
            model.choose(entry: "b", 0, isChapter: true)
            await library.player.settle()
            await library.player.settle()
            #expect((model.origin != nil) == isAway)
            answer()
        }
    }

    // MARK: - The library

    @Test func placesAloneAreReadOnlyForAListOnTheScreen() async {
        _ = await appears { library.isLoaded ? true : nil }
        let before = core.folderCalls.asked.count
        core.tell(places: ["book"])
        _ = await appears { library.revision == 1 ? true : nil }
        await library.refreshed()
        #expect(core.folderCalls.asked.count == before)
        library.showsList(true)
        await library.refreshed()
        #expect(core.folderCalls.asked.count == before + 1)
        core.tell(places: ["book"])
        _ = await appears { library.revision == 2 ? true : nil }
        await library.refreshed()
        #expect(core.folderCalls.asked.count == before + 2)
    }
}

extension LibraryModel {
    /// Lets the reads that were just asked for go through.
    fileprivate func refreshed() async { try? await Task.sleep(for: .milliseconds(50)) }
}

@MainActor struct ScrubPositionTests {
    @Test(arguments: [88.0, 100.0, 112.0])
    func grabbingTheThumbPreservesTheOffsetAndOnlySeeksAfterMoving(start: Double) {
        var drag = ScrubPosition(start: start, progress: 0.5, width: 200, thumb: 24)
        #expect(drag.target(translation: 0) == nil)
        drag.update(translation: 44)
        #expect(drag.preview == 0.75)
        #expect(drag.target(translation: -44) == 0.25)
        drag.update(translation: 0)
        #expect(drag.preview == 0.5)
        #expect(drag.target(translation: 0) == nil)
    }

    @Test func pressingTheTrackSeeksToThePointerAndClampsAtBothEnds() {
        let drag = ScrubPosition(start: 56, progress: 0.5, width: 200, thumb: 24)
        #expect(drag.target(translation: 0) == 0.25)
        #expect(drag.target(translation: -66) == 0)
        #expect(drag.target(translation: 154) == 1)
    }
}
