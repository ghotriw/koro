import Foundation
import KoroBindings
import Synchronization
import Testing

@testable import Koro

/// A sync that a test answers.
private final class FakeSync: KoroSyncProtocol {
    let looks = Calls<Void, FolderState> { .empty }
    let syncs = Calls<any SyncListener, SyncOutcome> { _ in
        SyncOutcome(devices: [], missing: 0, isComplete: true, blocked: [], leftOut: [])
    }
    func look(folder: any SyncFolder) throws -> FolderState { try looks.call(()) }
    let creations = Calls<Void, String> { "library" }
    func createLibrary(folder: any SyncFolder) throws -> String { try creations.call(()) }
    func sync(folder: any SyncFolder, options: SyncOptions, listener: any SyncListener) throws -> SyncOutcome {
        try syncs.call(listener)
    }
}

private final class FakeTime: BackgroundTime {
    private(set) var expires: (@MainActor @Sendable () -> Void)?
    func hold(_ expires: @escaping @MainActor @Sendable () -> Void) { self.expires = expires }
    func letGo() { expires = nil }
}

/// A folder that goes away with the test.
private final class Place {
    let url = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
    init() { try! FileManager.default.createDirectory(at: url, withIntermediateDirectories: true) }
    deinit { try? FileManager.default.removeItem(at: url) }

    func folder(_ name: String) throws -> URL {
        let folder = url.appending(path: name, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }
}

@MainActor @Suite(.timeLimit(.minutes(1))) struct SyncModelTests {
    private let place = Place()
    private let name = "SyncModelTests-\(UUID().uuidString)"
    private let fake = FakeSync()

    private func model(_ core: any KoroSyncProtocol, _ device: String = "", background: (any BackgroundTime)? = nil) -> SyncModel {
        SyncModel(core, defaults: UserDefaults(suiteName: name + device)!, background: background, patience: 0, allowsCopies: true)
    }

    private func forget(_ devices: [String] = [""]) {
        for device in devices { UserDefaults.standard.removePersistentDomain(forName: name + device) }
    }

    /// With the real core: what the user does on two devices.
    @Test func twoDevicesShareALibrary() async throws {
        defer { forget(["mac", "phone"]) }
        let shared = try place.folder("Koro")
        let mine = try KoroLibrary.open(folder: place.url.appending(path: "mac").path(percentEncoded: false))
        let other = try KoroLibrary.open(folder: place.url.appending(path: "phone").path(percentEncoded: false))
        let (mac, phone) = (model(KoroSync(library: mine), "mac"), model(KoroSync(library: other), "phone"))
        let folder = try mine.addFolder(
            new: FolderProperties(name: "Mine", icon: "star", continuousPlayback: true), cover: Data([1, 2]), parent: nil)
        let entry = try mine.addEntry(folder: folder, title: "One", markdown: "one two")

        await mac.choose(shared)
        #expect(!mac.isConnected)
        guard case .nothing = mac.found?.kind else { Issue.record("\(mac.problem ?? "")"); return }
        #expect(try FileManager.default.contentsOfDirectory(atPath: shared.path(percentEncoded: false)).isEmpty)
        await mac.connect()
        #expect(mac.isConnected && mac.found == nil && mac.folderName == "Koro" && mac.problem == nil)
        #expect(mac.summary?.outcome.isComplete == true)

        await phone.choose(shared)
        guard case .library = phone.found?.kind else { Issue.record("\(phone.problem ?? "")"); return }
        #expect(try other.folders().isEmpty)
        await phone.connect()
        #expect(try other.markdown(id: entry) == "one two")
        #expect(phone.summary?.outcome.devices.count == 1)

        // After a launch it goes on.
        try other.setFinished(id: entry, isFinished: true)
        let later = model(KoroSync(library: other), "phone")
        await later.open()
        #expect(later.isConnected && later.folderName == "Koro")
        await later.sync()
        await mac.sync()
        #expect(try mine.entry(id: entry).finishedAt != nil)
    }

    @Test func aFolderThatCannotBeUsedSaysWhy() async throws {
        defer { forget() }
        let sync = model(fake)
        for state in [FolderState.arriving, .severalLibraries, .otherFiles] {
            fake.looks.answer { _ in state }
            await sync.choose(place.url)
            #expect(sync.found == nil && !sync.isConnected)
            #expect(sync.problem == SyncError.NoLibrary(state: state).text)
        }
        await sync.choose(place.url.appending(path: "gone"))
        #expect(sync.problem == SyncError.AccessLost.text)
    }

    @Test func aFolderThatWasLostIsConnectedAgainAndNoOther() async throws {
        defer { forget() }
        let (first, second) = (try place.folder("First"), try place.folder("Second"))
        fake.looks.answer { _ in .library("library") }
        let sync = model(fake)
        await sync.choose(first)
        await sync.connect()
        try FileManager.default.removeItem(at: first)
        let later = model(fake)
        await later.open()
        #expect(later.isConnected && later.folderName == nil && later.problem != nil)

        for state in [FolderState.empty, .library("another")] {
            fake.looks.answer { _ in state }
            await later.choose(second)
            #expect(later.found == nil && later.folderName == nil && later.problem != nil)
        }
        fake.looks.answer { _ in .library("library") }
        await later.choose(second)
        #expect(later.folderName == "Second" && later.problem == nil)
        later.disconnect()
        #expect(!later.isConnected && !model(fake).isConnected)
    }

    @Test func itStopsWhenTheUserOrTheSystemSaysSo() async throws {
        defer { forget() }
        let time = FakeTime()
        fake.looks.answer { _ in .library("library") }
        let sync = model(fake, background: time)
        await sync.choose(place.url)
        await sync.connect()
        #expect(time.expires == nil)
        fake.syncs.hold()
        for stop in [{ sync.stop() }, { time.expires?() }] {
            let run = Task { await sync.sync() }
            let call = await fake.syncs.next()
            #expect(sync.isSyncing && call.asked.step(step: .merging))
            stop()
            #expect(!call.asked.step(step: .merging))
            call.fail(SyncError.Cancelled)
            await run.value
            #expect(!sync.isSyncing && sync.problem == nil && time.expires == nil)
        }
    }

    @Test func aLibraryThatArrivesMeanwhileIsOfferedInPlaceOfANewOne() async throws {
        defer { forget() }
        let sync = model(fake)
        await sync.choose(place.url)
        fake.creations.answer { _ in throw SyncError.NoLibrary(state: .library("theirs")) }
        await sync.connect()
        guard case .library("theirs") = sync.found?.kind else { Issue.record("\(sync.problem ?? "")"); return }
        #expect(!sync.isConnected && sync.problem == nil && fake.syncs.asked.isEmpty)
        await sync.connect()
        #expect(sync.isConnected && fake.syncs.asked.count == 1)
    }

    @Test func whatTheUserGivesUpConnectsNothing() async throws {
        defer { forget() }
        let sync = model(fake)
        fake.looks.hold()
        let looking = Task { await sync.choose(place.url) }
        let look = await fake.looks.next()
        sync.forgetChoice()
        look.answer(.library("library"))
        await looking.value
        #expect(sync.found == nil && !sync.isLooking && sync.problem == nil)

        fake.looks.answer { _ in .empty }
        await sync.choose(place.url)
        fake.creations.hold()
        let creating = Task { await sync.connect() }
        let creation = await fake.creations.next()
        sync.forgetChoice()
        creation.answer("library")
        await creating.value
        #expect(sync.found == nil && !sync.isConnected && !model(fake).isConnected && fake.syncs.asked.isEmpty)
    }

    /// What a text on the screen has not told yet, too.
    @Test func thePlacesAreStoredBeforeASync() async throws {
        defer { forget() }
        fake.looks.answer { _ in .library("library") }
        let (sync, player) = (model(fake), FakePlayer())
        let library = LibraryModel(FakeCore(), player: player, sound: FakeSound(), sync: sync)
        let stored = Flag()
        player.storeCalls.answer { _ in stored.set(true) }
        fake.syncs.answer { _ in
            #expect(stored.isSet)
            return SyncOutcome(devices: [], missing: 0, isComplete: true, blocked: [], leftOut: [])
        }
        await sync.choose(place.url)
        await sync.connect()
        #expect(sync.summary != nil && library.sync != nil)
    }

    @Test func aFolderThatWasMovedIsFoundEveryTime() async throws {
        defer { forget() }
        var folder = try place.folder("0")
        fake.looks.answer { _ in .library("library") }
        let sync = model(fake)
        await sync.choose(folder)
        await sync.connect()
        for name in ["1", "2"] {
            let next = place.url.appending(path: name, directoryHint: .isDirectory)
            try FileManager.default.moveItem(at: folder, to: next)
            folder = next
            let later = model(fake)
            await later.open()
            #expect(later.folderName == name && later.problem == nil)
        }
    }

    @Test func audioStaysOutWhenTheUserSaysSo() {
        defer { forget() }
        #expect(model(fake).syncsAudio)
        model(fake).syncsAudio = false
        #expect(!model(fake).syncsAudio)
    }
}

@Suite struct CloudFolderTests {
    private let place = Place()
    private var folder: CloudFolder { CloudFolder(place.url, patience: 1) }

    private func file(_ text: String) throws -> String {
        let file = URL.temporaryDirectory.appending(path: UUID().uuidString)
        try text.write(to: file, atomically: true, encoding: .utf8)
        return file.path(percentEncoded: false)
    }

    @Test func filesComeAndGo() throws {
        let names = ["devices/one/a.gz", "library/b.json", "objects/ab/cd"]
        for name in names { try folder.put(file: file(name), name: name) }
        try "x".write(to: place.url.appending(path: ".hidden"), atomically: true, encoding: .utf8)
        #expect(try folder.list(prefix: "").map(\.name) == names)
        #expect(try folder.list(prefix: "devices/one/") == [SharedFile(name: names[0], size: 16)])
        #expect(try folder.list(prefix: "nothing/").isEmpty)

        let copy = URL.temporaryDirectory.appending(path: UUID().uuidString)
        #expect(try folder.copy(name: names[2], destination: copy.path(percentEncoded: false)) == .here)
        #expect(try String(contentsOf: copy, encoding: .utf8) == names[2])
        // What is there stays.
        try folder.put(file: file("other"), name: names[2])
        #expect(try String(contentsOf: place.url.appending(path: names[2]), encoding: .utf8) == names[2])

        try folder.delete(name: names[2])
        try folder.delete(name: names[2])
        #expect(try folder.copy(name: names[2], destination: copy.path(percentEncoded: false)) == .missing)
    }

    /// What belongs there can still be on its way.
    @Test func aFolderWithNothingInItIsListed() throws {
        try FileManager.default.createDirectory(at: place.url.appending(path: "devices"), withIntermediateDirectories: true)
        #expect(try folder.list(prefix: "").map(\.name) == ["devices/"])
        #expect(try folder.list(prefix: "devices/").map(\.name) == ["devices/"])
        #expect(try folder.list(prefix: "objects/").isEmpty)
    }

    /// The last file tells the others of all the rest.
    @Test func nothingIsPutOnceTheUserStopped() throws {
        let isStopped = Flag()
        isStopped.set(true)
        let stopped = CloudFolder(place.url, isStopped: isStopped)
        #expect(throws: FolderProblem.self) { try stopped.put(file: file("a"), name: "a") }
        #expect(try folder.list(prefix: "").isEmpty)
    }

    /// Or the folder would look like one whose library is still arriving, and could not be used any more.
    @Test func aFileThatCannotBePutLeavesNoFolder() async throws {
        let (held, done) = (DispatchSemaphore(value: 0), DispatchSemaphore(value: 0))
        let url = place.url.appending(path: "library/a.json")
        DispatchQueue.global().async {
            NSFileCoordinator().coordinate(writingItemAt: url, error: nil) { _ in
                held.signal()
                done.wait()
            }
        }
        let file = try file("a")
        await #expect(throws: FolderProblem.self) {
            try await blocking { [folder] in
                held.wait()
                defer { done.signal() }
                try folder.put(file: file, name: "library/a.json")
            }
        }
        #expect(try folder.list(prefix: "").isEmpty)
        try folder.put(file: file, name: "library/a.json")
        #expect(try folder.list(prefix: "").count == 1)
    }

    @Test func aFolderThatIsGoneIsNotAnEmptyOneAndDoesNotComeBack() throws {
        try FileManager.default.removeItem(at: place.url)
        for call in [
            { _ = try folder.list(prefix: "") }, { _ = try folder.copy(name: "a", destination: "/dev/null") },
            { try folder.put(file: file("a"), name: "a") }, { try folder.delete(name: "a") },
        ] {
            #expect { try call() } throws: { if case FolderProblem.AccessLost = $0 { true } else { false } }
        }
        #expect(!FileManager.default.fileExists(atPath: place.url.path(percentEncoded: false)))
    }

    /// Another process that does not let go must not hold up the sync for ever.
    @Test func aFileThatIsHeldIsTakenLater() async throws {
        try folder.put(file: file("a"), name: "a")
        let (held, done) = (DispatchSemaphore(value: 0), DispatchSemaphore(value: 0))
        let url = place.url.appending(path: "a")
        DispatchQueue.global().async {
            NSFileCoordinator().coordinate(writingItemAt: url, error: nil) { _ in
                held.signal()
                done.wait()
            }
        }
        let copied = try await blocking { [folder] in
            held.wait()
            defer { done.signal() }
            return try folder.copy(name: "a", destination: URL.temporaryDirectory.appending(path: UUID().uuidString).path(percentEncoded: false))
        }
        #expect(copied == .coming)
    }
}
