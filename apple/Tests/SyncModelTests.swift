import Foundation
import KoroBindings
import Synchronization
import Testing

@testable import Koro

/// A sync that a test answers.
private final class FakeSync: KoroSyncProtocol {
    let looks = Calls<Void, FolderState> { .empty }
    let syncs = Calls<(wish: SyncWish?, listener: any SyncListener), SyncOutcome> { _ in .usual }
    let news = Calls<Void, Bool> { false }
    func hasNews(folder: any SyncFolder) throws -> Bool { try news.call(()) }
    func look(folder: any SyncFolder) throws -> FolderState { try looks.call(()) }
    let creations = Calls<Void, String> { "library" }
    func createLibrary(folder: any SyncFolder) throws -> String { try creations.call(()) }
    func sync(folder: any SyncFolder, options: SyncOptions, listener: any SyncListener) throws -> SyncOutcome {
        try syncs.call((options.wish, listener))
    }
}

extension SyncOutcome {
    fileprivate static let usual = SyncOutcome(devices: [], missing: 0, isComplete: true, blocked: [], leftOut: [], space: nil, kept: nil)
}

/// Says what a test wants.
private final class FakeSchedule: KoroSyncScheduleProtocol {
    private let state = Mutex<(told: [SyncEvent], due: Double?, unpublished: Bool)>(([], nil, false))
    var told: [SyncEvent] { state.withLock { $0.told } }
    func set(due: Double? = nil, unpublished: Bool = false) { state.withLock { ($0.due, $0.unpublished) = (due, unpublished) } }
    func tell(event: SyncEvent) {
        state.withLock {
            $0.told.append(event)
            // As the real one: it is over with the sync.
            if event == .began { ($0.due, $0.unpublished) = (nil, false) }
        }
    }
    func due() -> Double? { state.withLock { $0.due } }
    func hasUnpublished() -> Bool { state.withLock { $0.unpublished } }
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

    private func model(_ core: any KoroSyncProtocol, _ device: String = "", background: (any BackgroundTime)? = nil, schedule: (any KoroSyncScheduleProtocol)? = nil) -> SyncModel {
        SyncModel(core, defaults: UserDefaults(suiteName: name + device)!, background: background, schedule: schedule, allowsCopies: true)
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
        await later.disconnect()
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
            #expect(sync.isSyncing && call.asked.listener.step(step: .merging) == .go)
            stop()
            #expect(call.asked.listener.step(step: .merging) == .stop)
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
            return .usual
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

    @Test func whatTheUserTurnsOffStaysOff() {
        defer { forget() }
        #expect(model(fake).syncsAudio && model(fake).syncsAutomatically)
        model(fake).syncsAudio = false
        model(fake).syncsAutomatically = false
        #expect(!model(fake).syncsAudio && !model(fake).syncsAutomatically)
    }

    private func connected(_ schedule: FakeSchedule? = nil) async -> SyncModel {
        fake.looks.answer { _ in .library("library") }
        let sync = model(fake, schedule: schedule)
        await sync.choose(place.url)
        await sync.connect()
        #expect(sync.isConnected && fake.syncs.asked.count == 1)
        return sync
    }

    private func isSoon(_ condition: () -> Bool) async -> Bool {
        for _ in 0..<500 where !condition() { try? await Task.sleep(for: .milliseconds(10)) }
        return condition()
    }

    @Test func whatTheUserAgreedToWaitsForTheSyncThatRunsAndGoesWithIt() async throws {
        defer { forget() }
        let sync = await connected()
        for stops in [false, true] {
            fake.syncs.hold()
            let count = fake.syncs.asked.count
            let first = Task { await sync.sync() }
            let call = await fake.syncs.next()
            let second = Task { await sync.sync(.cleanUp) }
            try await Task.sleep(for: .milliseconds(50))
            #expect(fake.syncs.asked.count == count + 1)
            fake.syncs.answer { _ in .usual }
            if stops { sync.stop() }
            call.answer(.usual)
            await first.value
            await second.value
            #expect(fake.syncs.asked.count == count + (stops ? 1 : 2))
            if !stops {
                // Nobody knows what is needed.
                #expect(fake.syncs.asked.last?.wish == .cleanUp && sync.problem != nil)
            }
        }
    }

    @Test func aDeviceThatWasNotForgottenIsAskedAboutAgain() async throws {
        defer { forget() }
        let sync = await connected()
        let phone = SeenDevice(id: "phone", name: "Phone", publishedAt: 0, state: .merged)
        fake.syncs.answer {
            var outcome = SyncOutcome.usual
            if case .forget(_, anyway: false) = $0.wish { (outcome.devices, outcome.kept) = ([phone], .hasMore) }
            return outcome
        }
        await sync.sync(.forget(device: "phone", anyway: false))
        #expect(sync.notForgotten?.device == phone && sync.notForgotten?.reason == .hasMore)
        sync.notForgotten = nil
        await sync.sync(.forget(device: "phone", anyway: true))
        #expect(sync.notForgotten == nil && sync.problem == nil)
    }

    /// It is seen to run before it does anything.
    @Test func aStopRightAtTheBeginningIsNotLost() async throws {
        defer { forget() }
        let sync = await connected()
        fake.syncs.answer {
            #expect($0.listener.step(step: .merging) == .stop)
            throw SyncError.Cancelled
        }
        let run = Task { await sync.sync(.cleanUp) }
        while !sync.isSyncing { await Task.yield() }
        sync.stop()
        await run.value
        #expect(fake.syncs.asked.count == 2 && sync.problem == nil)
    }

    /// One can have begun by itself while the dialog was open.
    @Test func aFolderIsGivenUpOrChosenAlsoDuringASync() async throws {
        defer { forget() }
        let sync = await connected()
        for disconnects in [false, true] {
            fake.syncs.hold()
            let run = Task { await sync.sync() }
            let call = await fake.syncs.next()
            let other = Task { if disconnects { await sync.disconnect() } else { await sync.choose(place.url) } }
            try await Task.sleep(for: .milliseconds(50))
            #expect(sync.isConnected && sync.isSyncing)
            #expect(call.asked.listener.step(step: .merging) == (disconnects ? .stop : .go))
            call.fail(SyncError.Cancelled)
            await run.value
            await other.value
            #expect(sync.isConnected == !disconnects && sync.problem == nil && !sync.isLooking)
        }
    }

    // MARK: - By itself

    @Test func itSyncsWhenItIsDueAndOnlyInAnOpenedApp() async throws {
        defer { forget() }
        let schedule = FakeSchedule()
        let sync = await connected(schedule)
        #expect(schedule.told == [.began, .ended(.complete)])
        schedule.set(due: 0)
        sync.automatic?.tell(.libraryChanged)
        try await Task.sleep(for: .milliseconds(100))
        #expect(fake.syncs.asked.count == 1)
        sync.automatic?.cameToFront()
        #expect(await isSoon { fake.syncs.asked.count == 2 && !sync.isSyncing })

        sync.syncsAutomatically = false
        schedule.set(due: 0)
        sync.automatic?.cameToFront()
        try await Task.sleep(for: .milliseconds(100))
        #expect(fake.syncs.asked.count == 2)
        sync.syncsAutomatically = true
        #expect(await isSoon { fake.syncs.asked.count == 3 && !sync.isSyncing })
        #expect(schedule.told.filter { $0 == .wanted }.count == 3 && schedule.told.contains(.returned))

        // The user is choosing another folder.
        fake.looks.hold()
        let choosing = Task { await sync.choose(place.url) }
        let look = await fake.looks.next()
        schedule.set(due: 0)
        sync.automatic?.tell(.libraryChanged)
        try await Task.sleep(for: .milliseconds(100))
        #expect(fake.syncs.asked.count == 3)
        look.answer(.library("library"))
        await choosing.value
        #expect(await isSoon { fake.syncs.asked.count == 4 })
    }

    @Test func aFailureAndAStopAreToldApart() async throws {
        defer { forget() }
        let schedule = FakeSchedule()
        let sync = await connected(schedule)
        fake.syncs.answer { _ in throw SyncError.Failed(reason: "no") }
        await sync.sync()
        fake.syncs.answer { _ in throw SyncError.Cancelled }
        await sync.sync()
        fake.syncs.answer { _ in
            var outcome = SyncOutcome.usual
            outcome.isComplete = false
            return outcome
        }
        await sync.sync()
        #expect(schedule.told.suffix(5) == [.ended(.failed), .began, .ended(.stopped), .began, .ended(.incomplete)])
        // A folder that is gone is tried again later, and not at once for ever.
        try FileManager.default.removeItem(at: place.url)
        let later = model(fake, schedule: schedule)
        await later.sync()
        #expect(schedule.told.last == .ended(.failed) && later.problem != nil)
    }

    @Test func onlyWhatTheUserChangedIsPublished() async throws {
        defer { forget() }
        let schedule = FakeSchedule()
        let (sync, core) = (model(fake, schedule: schedule), FakeCore())
        let library = LibraryModel(core, player: FakePlayer(), sound: FakeSound(), sync: sync)
        core.tell(jobs: ["a"])
        core.tell(entries: ["a"], areMerged: true)
        core.tell(places: ["a"])
        #expect(await isSoon { !schedule.told.isEmpty })
        try await Task.sleep(for: .milliseconds(50))
        #expect(schedule.told == [.libraryChanged] && library.sync != nil)
    }

    @Test func leavingTheAppPublishesAtOnceWhatIsNotPublished() async throws {
        defer { forget() }
        let schedule = FakeSchedule()
        let sync = await connected(schedule)
        let automatic = try #require(sync.automatic)
        automatic.cameToFront()
        automatic.wentAway()
        await automatic.publish()
        #expect(fake.syncs.asked.count == 1)

        automatic.cameToFront()
        schedule.set(unpublished: true)
        fake.syncs.hold()
        automatic.wentAway()
        let leaving = Task { await automatic.publish() }
        let call = await fake.syncs.next()
        #expect(call.asked.listener.step(step: .merging) == .hurry)
        // Back before it ended.
        automatic.cameToFront()
        #expect(call.asked.listener.step(step: .merging) == .go)
        call.answer(.usual)
        await leaving.value
        #expect(!sync.isSyncing && fake.syncs.asked.count == 2)

        // Back while the library was still storing: nothing hurries any more.
        schedule.set(unpublished: true)
        automatic.wentAway()
        automatic.cameToFront()
        await automatic.publish()
        #expect(fake.syncs.asked.count == 2 && !automatic.hurries.isSet)

        sync.syncsAutomatically = false
        schedule.set(unpublished: true)
        automatic.wentAway()
        await automatic.publish()
        #expect(fake.syncs.asked.count == 2)
    }

    @Test func itLooksWhenSomethingChangesInTheFolder() async throws {
        defer { forget() }
        let schedule = FakeSchedule()
        let sync = await connected(schedule)
        sync.automatic?.cameToFront()
        #expect(await isSoon { !fake.news.asked.isEmpty })
        try await Task.sleep(for: .milliseconds(200))
        #expect(!schedule.told.contains(.folderChanged))
        fake.news.answer { true }
        // As another process does.
        let (file, folder) = (place.url.appending(path: "devices/a/b.gz"), place.url.appending(path: "devices/a"))
        try await blocking {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            var refused: NSError?
            NSFileCoordinator().coordinate(writingItemAt: file, error: &refused) { try? Data("x".utf8).write(to: $0) }
        }
        #expect(await isSoon { schedule.told.contains(.folderChanged) })
    }

    @Test func aFolderThatWasMovedMeanwhileIsFoundOnReturn() async throws {
        defer { forget() }
        let folder = try place.folder("Before")
        fake.looks.answer { _ in .library("library") }
        let sync = model(fake, schedule: FakeSchedule())
        await sync.choose(folder)
        await sync.connect()
        try FileManager.default.moveItem(at: folder, to: place.url.appending(path: "After"))
        sync.automatic?.cameToFront()
        #expect(await isSoon { sync.folderName == "After" && !sync.isLooking })
        // What is asked for meanwhile is done.
        sync.automatic?.cameToFront()
        let opening = Task { await sync.open() }
        await Task.yield()
        await sync.sync()
        await opening.value
        #expect(fake.syncs.asked.count == 2)
    }

    @Test func theFolderIsWatchedOnlyWhileItIsNeeded() async throws {
        defer { forget() }
        let sync = await connected(FakeSchedule())
        let automatic = try #require(sync.automatic)
        #expect(!automatic.isWatching)
        automatic.cameToFront()
        #expect(await isSoon { automatic.isWatching && !sync.isLooking })
        automatic.wentAway()
        #expect(!automatic.isWatching)
        automatic.cameToFront()
        #expect(await isSoon { automatic.isWatching && !sync.isLooking })
        sync.syncsAutomatically = false
        #expect(!automatic.isWatching)
        sync.syncsAutomatically = true
        #expect(automatic.isWatching)
        await sync.disconnect()
        #expect(!automatic.isWatching && sync.folder == nil)
    }

    /// With the real core and its times, which begin with a sync at once.
    @Test func aDeviceThatIsOpenedTakesWhatTheOtherPublished() async throws {
        defer { forget(["mac", "phone"]) }
        let shared = try place.folder("Koro")
        let mine = try KoroLibrary.open(folder: place.url.appending(path: "mac").path(percentEncoded: false))
        let other = try KoroLibrary.open(folder: place.url.appending(path: "phone").path(percentEncoded: false))
        let (mac, phone) = (model(KoroSync(library: mine), "mac"), model(KoroSync(library: other), "phone"))
        for sync in [mac, phone] {
            await sync.choose(shared)
            await sync.connect()
        }
        _ = try mine.addFolder(new: FolderProperties(name: "Mine", icon: "star", continuousPlayback: true), cover: nil, parent: nil)
        await mac.sync()
        let news = (await phone.hasNews(), await mac.hasNews())
        #expect(news == (true, false))
        let later = model(KoroSync(library: other), "phone", schedule: KoroSyncSchedule())
        later.automatic?.cameToFront()
        #expect(await isSoon { later.summary != nil && !later.isSyncing })
        #expect(try other.folders().count == 1)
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

    @Test func onlyObjectsAreRemovedFromTheDevice() {
        let hash = "ab" + String(repeating: "0", count: 62)
        #expect(CloudFolder.isObject("objects/ab/" + hash))
        for name in ["objects/ab/", "objects/cd/" + hash, "objects/ab/note.txt", "objects/" + hash, "objects/ab/\(hash).pdf"] {
            #expect(!CloudFolder.isObject(name))
        }
    }

    /// What iCloud does not have is never removed.
    @Test func copiesOutsideICloudStay() throws {
        try folder.put(file: file("a"), name: "objects/ab/a")
        let (gone, areLeft) = folder.freeCopies(except: [])
        #expect(gone.isEmpty && !areLeft)
        #expect(try folder.list(prefix: "objects/").count == 1)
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
