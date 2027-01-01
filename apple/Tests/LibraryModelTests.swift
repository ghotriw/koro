import Foundation
import KoroBindings
import Testing

@testable import Koro

@MainActor @Suite(.timeLimit(.minutes(1))) struct LibraryModelTests {
    let core = FakeCore()
    let player = FakePlayer()
    let library: LibraryModel
    let first = WindowModel()
    let second = WindowModel()

    init() {
        library = LibraryModel(core, player: player, sound: FakeSound())
        library.use(first)
        library.use(second)
    }

    // MARK: - Cancelled tasks

    @Test func whatACancelledTaskReadIsDropped() async {
        core.noteCalls.hold()
        for result in [Result<[EntryNote], any Error>.success([]), .failure(Broken())] {
            let task = Task { try await library.ask { try $0.notes(scope: .entry("a")) } }
            let call = await core.noteCalls.next()
            task.cancel()
            switch result {
            case .success(let notes): call.answer(notes)
            case .failure(let error): call.fail(error)
            }
            await #expect(throws: CancellationError.self) { try await task.value }
        }
    }

    @Test func aCancelledReadSaysNothing() async {
        core.noteCalls.hold()
        let task = Task { await library.attempt(in: first) { _ = try await library.ask { try $0.notes(scope: .entry("a")) } } }
        let call = await core.noteCalls.next()
        task.cancel()
        call.fail(Broken())
        #expect(await task.value == false)
        #expect(first.problem == nil && second.problem == nil)
    }

    @Test func aChangeKeepsItsResultWhenItsTaskIsCancelled() async throws {
        core.finishCalls.hold()
        let task = Task {
            try await library.inOrder { core in
                try core.setFinished(id: "a", isFinished: true)
                return "made"
            }
        }
        let call = await core.finishCalls.next()
        task.cancel()
        call.answer(())
        #expect(try await task.value == "made")
    }

    @Test func anImportKeepsItsResultWhenItsTaskIsCancelled() async throws {
        core.importCalls.hold()
        let task = try #require(library.importBook(URL(filePath: "/x.epub"), in: first))
        let call = await core.importCalls.next()
        task.cancel()
        call.answer(ImportOutcome(folder: "book", title: "X", chapterCount: 1, losses: ["tables"]))
        await task.value
        #expect(first.problem?.contains("tables") == true)
        #expect(second.problem == nil)
        #expect(library.importing == nil)
    }

    // MARK: - Windows

    @Test func aFailureIsSaidInTheWindowThatAsked() async {
        library.change(in: first) { try $0.deleteNote(id: "x") }
        #expect(await appears { first.problem } == "Broken")
        #expect(second.problem == nil)
    }

    @Test func whatNoWindowAskedForIsSaidInTheOneUsedLast() async {
        await library.importBook(URL(filePath: "/x.epub"))?.value
        #expect(second.problem == "Broken")
        #expect(first.problem == nil)
        second.problem = nil
        library.use(first)
        library.show("Text")
        #expect(first.problem == "Text")
        #expect(second.problem == nil)
    }

    @Test func aFailureOfAClosedWindowIsSaidInAnother() {
        library.close(second)
        library.show("Text", in: second)
        #expect(first.problem == "Text")
        #expect(second.problem == nil)
    }

    @Test func withoutAWindowAFailureWaitsForOne() {
        library.close(first)
        library.close(second)
        library.show("Text")
        let new = WindowModel()
        library.use(new)
        #expect(new.problem == "Text")
        new.problem = nil
        library.use(new)
        #expect(new.problem == nil)
    }

    // MARK: - Changes

    @Test func changesAreMadeInTheOrderTheyWereAskedFor() async throws {
        for number in 0..<50 { library.change(in: first) { try $0.setFinished(id: "\(number)", isFinished: true) } }
        try await library.inOrder { _ in }
        #expect(core.finishCalls.asked == (0..<50).map(String.init))
    }

    @Test func foldersThatChangeWhileTheyAreReadAreReadAgain() async {
        // Those of the start.
        _ = await appears { library.isLoaded ? true : nil }
        core.folderCalls.hold()
        let first = Task { await library.refresh() }
        let old = await core.folderCalls.next()
        await library.refresh()
        await library.refresh()
        core.folderCalls.answer { [.sample("new")] }
        let before = core.folderCalls.asked.count
        old.answer([.sample("old")])
        await first.value
        #expect(library.folders.map(\.id) == ["new"])
        #expect(core.folderCalls.asked.count == before + 1)
    }

    @Test func screensHearOnlyOfWhatChanged() async {
        core.tell(notes: ["a"])
        _ = await appears { library.revision == 1 ? true : nil }
        #expect(library.noteRevision == 1)
        #expect(library.entryRevision == 0)
        core.tell(entries: ["a"])
        _ = await appears { library.revision == 2 ? true : nil }
        #expect(library.noteRevision == 1)
        #expect(library.entryRevision == 1)
    }

    /// With all that is in it, before the core says that it is no text.
    @Test func aFolderThatIsDroppedIsNotCopied() async throws {
        let folder = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        library.addTextFiles([folder], to: "folder", in: first)
        while first.problem == nil { try await Task.sleep(for: .milliseconds(10)) }
        #expect(first.problem?.contains("It is no text file") == true)
    }
}
