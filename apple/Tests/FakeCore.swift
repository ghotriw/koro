import Foundation
import KoroBindings
import Observation
import Synchronization

@testable import Koro

/// Calls of the core that wait until the test answers them, so that the test says in which order they end.
final class Calls<Asked: Sendable, Answer: Sendable>: Sendable {
    final class Call: Sendable {
        let asked: Asked
        private let answered = DispatchSemaphore(value: 0)
        private let result = Mutex<Result<Answer, any Error>?>(nil)

        fileprivate init(_ asked: Asked) { self.asked = asked }

        func answer(_ answer: Answer) { finish(.success(answer)) }
        func fail(_ error: any Error) { finish(.failure(error)) }

        private func finish(_ result: Result<Answer, any Error>) {
            self.result.withLock { $0 = result }
            answered.signal()
        }

        fileprivate func wait() throws -> Answer {
            answered.wait()
            return try result.withLock { $0! }.get()
        }
    }

    private struct State {
        var usual: (@Sendable (Asked) throws -> Answer)?
        var asked: [Asked] = []
    }

    private let state: Mutex<State>
    private let (held, arrival) = AsyncStream.makeStream(of: Call.self)

    init(_ usual: @escaping @Sendable (Asked) throws -> Answer) { state = Mutex(State(usual: usual)) }

    /// All there were, in their order.
    var asked: [Asked] { state.withLock { $0.asked } }

    /// From now on they wait for the test.
    func hold() { state.withLock { $0.usual = nil } }

    /// From now on they are answered at once. Those that wait go on waiting.
    func answer(_ usual: @escaping @Sendable (Asked) throws -> Answer) { state.withLock { $0.usual = usual } }

    /// The next one that waits.
    func next() async -> Call {
        for await call in held { return call }
        fatalError("The test was cancelled")
    }

    func call(_ asked: Asked) throws -> Answer {
        let usual = state.withLock {
            $0.asked.append(asked)
            return $0.usual
        }
        if let usual { return try usual(asked) }
        let call = Call(asked)
        arrival.yield(call)
        return try call.wait()
    }
}

struct Broken: LocalizedError {
    var errorDescription: String? { "Broken" }
}

/// A core without a library. What a test does not expect fails.
final class FakeCore: KoroLibraryProtocol {
    let folderCalls = Calls<Void, [Folder]> { [] }
    let entryCalls = Calls<String, Entry> { .sample($0) }
    let textCalls = Calls<String, ReadingText> { _ in .sample }
    let noteCalls = Calls<String, [EntryNote]> { _ in [] }
    let targetCalls = Calls<UInt32, TextTarget?> { _ in nil }
    let finishCalls = Calls<String, Void> { _ in }
    let importCalls = Calls<String, ImportOutcome> { _ in throw Broken() }
    private let observer = Mutex<(any LibraryObserver)?>(nil)

    func tell(folders: Set<String> = [], places: Set<String> = [], entries: Set<String> = [], notes: Set<String> = [], jobs: Set<String> = [], areMerged: Bool = false) {
        observer.withLock { $0 }?.changed(changes: Changes(folders: folders, folderPlaces: places, entries: entries, places: [], notes: notes, jobs: jobs, areMerged: areMerged))
    }

    func setObserver(observer: (any LibraryObserver)?) { self.observer.withLock { $0 = observer } }
    func folders() throws -> [Folder] { try folderCalls.call(()) }
    func folder(id: String) throws -> Folder { .sample(id) }
    func entry(id: String) throws -> Entry { try entryCalls.call(id) }
    func openBook(id: String, place: OpeningPlace) throws -> OpenText {
        OpenText(title: id, book: id, entry: nil, text: try textCalls.call(id), place: nil, images: [:])
    }
    func openEntry(id: String, place: OpeningPlace) throws -> OpenText {
        let entry = try entryCalls.call(id)
        return OpenText(title: id, book: nil, entry: entry, text: try textCalls.call(id), place: nil, images: [:])
    }
    func reopenEntry(id: String, offset: UInt32, madeIn: TextIdentity) throws -> OpenText {
        var open = try openEntry(id: id, place: .saved)
        open.place = ReadingPlace(entry: id, offset: offset)
        return open
    }
    func notes(scope: NotesScope) throws -> [NoteSection] {
        let id = switch scope {
        case .entry(let id), .book(let id): id
        case .all: ""
        }
        return [NoteSection(id: "a", entry: nil, book: nil, notes: try noteCalls.call(id))]
    }
    func targetAt(id: String, offset: UInt32) throws -> TextTarget? { try targetCalls.call(offset) }
    func importBook(request: ImportRequest, listener: any ImportListener) throws -> ImportOutcome {
        try importCalls.call(request.fileName ?? "")
    }

    func addEntryWithId(folder: String, title: String, markdown: String, id: String) throws -> String { throw Broken() }
    func addEntry(folder: String, title: String, markdown: String) throws -> String { throw Broken() }
    func addFolder(new: FolderProperties, cover: Data?, parent: String?) throws -> String { throw Broken() }
    func addNote(new: NewNote) throws -> String { throw Broken() }
    func addTextFile(folder: String, file: String, name: String) throws -> String { throw Broken() }
    func book(id: String) throws -> BookPage { throw Broken() }
    func changeFolder(id: String, from: FolderProperties, to: FolderProperties, cover: CoverChange?) throws { throw Broken() }
    func deleteEntry(id: String) throws { throw Broken() }
    func deleteFolder(id: String, agreed: UInt64) throws { throw Broken() }
    func deleteNote(id: String) throws { throw Broken() }
    func editEntry(id: String, title: TextChange?, markdown: TextChange?, agreed: String?) throws { throw Broken() }
    func entries(folder: String) throws -> [Entry] { throw Broken() }
    func entryForEditing(id: String) throws -> EntryForEditing { throw Broken() }
    func markdown(id: String) throws -> String { throw Broken() }
    func moveEntry(id: String, folder: String) throws { throw Broken() }
    func moveFolder(id: String, parent: String?) throws { throw Broken() }
    func orderEntries(folder: String, order: [String]) throws { throw Broken() }
    func setComment(id: String, comment: TextChange) throws { throw Broken() }
    func setFinished(id: String, isFinished: Bool) throws { try finishCalls.call(id) }
    func setSpeech(id: String, speech: Speech) throws { throw Broken() }
    func words(id: String) throws -> [TimedWord] { throw Broken() }
}

/// A player that does nothing by itself.
final class FakePlayer: KoroPlayerProtocol {
    let calls = Calls<PlayerEvent, PlayerAnswer> { _ in PlayerAnswer(commands: [], shown: nil, stores: false, wantsSpeech: false) }
    let storeCalls = Calls<Void, Void> { _ in }

    func handle(event: PlayerEvent) -> PlayerAnswer { try! calls.call(event) }
    func store() throws { try storeCalls.call(()) }
    func make(number: UInt64) throws {}
    func take(number: UInt64, from: UInt64?, count: UInt32) -> SpeechSound { .notYet }
    func unloadModel() -> Bool { true }

    /// What the readers told, but for which text they opened and that they closed.
    var read: [ReaderEvent] {
        calls.asked.compactMap {
            guard case .reader(_, let event) = $0 else { return nil }
            switch event {
            case .opened, .closed: return nil
            default: return event
            }
        }
    }
}

@MainActor final class FakeSound: SoundOutput {
    var report: (UInt64, SoundReport) -> Void = { _, _ in }
    var settle: (@escaping @MainActor () -> Void) -> Void = { _ in }
    var happened: (PlayerEvent) -> Void = { _ in }
    var commands: [PlayerCommand] = []
    func carryOut(_ command: PlayerCommand) { commands.append(command) }
}

extension PlayerShown {
    static func sample(_ entry: String?, readers: [ShownReader] = [], word: SpokenWord? = nil, isWanted: Bool = true) -> Self {
        PlayerShown(
            state: isWanted ? .playing : .paused, entry: entry, title: "", folder: "book", inBook: true, isWanted: isWanted,
            isPreview: false, isOffered: true, seconds: 0, duration: 10, share: 0, rate: 1, word: word, canSeek: true, canSkip: true,
            canGoNext: true, canGoPrevious: false, question: nil, skipped: nil, readers: readers)
    }
}

extension TextPlace {
    static func sample(_ entry: String, _ offset: UInt32) -> Self {
        TextPlace(entry: entry, offset: offset, text: TextIdentity(version: 1, hash: entry))
    }
}

/// Waits until what `value` reads is there.
@MainActor func appears<T: Sendable>(_ value: @escaping @MainActor @Sendable () -> T?) async -> T {
    for await found in Observations(value) { if let found { return found } }
    fatalError("The test was cancelled")
}

// MARK: - Samples

extension Folder {
    static func sample(_ id: String) -> Folder {
        Folder(
            id: id, parent: nil, name: id, icon: "folder.fill", kind: .book, isImportedBook: true, createdAt: 0, cover: nil,
            continuousPlayback: true, credits: [], language: nil, description: nil,
            contents: Contents(folders: 0, books: 0, entries: 2), members: 0, itemCount: 2, lastActivityAt: 0, lastEntry: nil,
            readingPlace: nil, speech: nil)
    }
}

extension Entry {
    static func sample(_ id: String, source: String = "1") -> Entry {
        Entry(
            id: id, folder: "book", title: id, kind: .markdown, isPrimary: true, readsInBook: false, createdAt: 0, finishedAt: nil, sourceHash: source,
            text: TextIdentity(version: 1, hash: id), textLength: 10, place: nil, audio: .none, audioHash: nil, audioOrigin: nil,
            audioSize: nil)
    }
}

extension ReadingText {
    /// The chapters "a", from 0 to 10, and "b", from 11 to 21.
    static let sample = ReadingText(
        text: "0123456789\n0123456789",
        blocks: [(0, 10), (11, 21)].map {
            ReadingBlock(start: $0.0, end: $0.1, kind: .paragraph, quotes: 0, lists: 0, marker: .none)
        },
        spans: [],
        chapters: [("a", 0, 10, 0), ("b", 11, 21, 1)].map {
            ReadingChapter(
                entry: $0.0, title: $0.0, start: $0.1, end: $0.2, firstBlock: $0.3, text: TextIdentity(version: 1, hash: $0.0))
        })

    /// The entry "a" after an edit.
    static let changed = ReadingText(
        text: "changed", blocks: [ReadingBlock(start: 0, end: 7, kind: .paragraph, quotes: 0, lists: 0, marker: .none)], spans: [],
        chapters: [
            ReadingChapter(entry: "a", title: "a", start: 0, end: 7, firstBlock: 0, text: TextIdentity(version: 1, hash: "2"))
        ])
}

extension EntryNote {
    static func sample(_ start: UInt32, _ end: UInt32, text: String = "a") -> EntryNote {
        EntryNote(id: "note", entry: "a", quote: "", comment: "", range: TextRange(start: start, end: end),
            text: TextIdentity(version: 1, hash: text), createdAt: 0)
    }
}
