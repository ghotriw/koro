import Foundation
import Testing

@testable import KoroModels

/// A pack served by the stub under its own repository name, so tests can run in parallel.
private struct Fixture {
    let box = Sandbox()
    let contents = ["a.bin": Data("aaaa".utf8), "b.bin": Data("bbbbbb".utf8)]
    let repository = "test/\(UUID().uuidString)"
    let pack: ModelPack

    init(id: String = "kokoro", delay: TimeInterval = 0) {
        let base = makePack(contents, id: id)
        pack = ModelPack(id: id, repository: repository, revision: base.revision, files: base.files)
        for (path, data) in contents { serve(path, .init(body: data, delay: delay)) }
    }

    func serve(_ path: String, _ reply: StubURLProtocol.Reply) {
        StubURLProtocol.serve(reply, at: "\(repository)/\(path)")
    }

    var requests: [String] { StubURLProtocol.requests(repository).sorted() }

    @MainActor func store(capacity: Int64 = .max, packs: [ModelPack]? = nil) throws -> ModelStore {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubURLProtocol.self]
        return ModelStore(
            packs: packs ?? [pack], files: try box.files(capacity: capacity),
            configuration: configuration)
    }
}

private struct Timeout: Error { let state: ModelInstallState }

extension ModelStore {
    @discardableResult
    func wait(for id: String, until done: (ModelInstallState) -> Bool) async throws -> ModelInstallState {
        let deadline = ContinuousClock.now + .seconds(5)
        while !done(state(for: id)) {
            guard ContinuousClock.now < deadline else { throw Timeout(state: state(for: id)) }
            try await Task.sleep(for: .milliseconds(5))
        }
        return state(for: id)
    }

    /// Waits until the download ends one way or the other.
    func settle(_ id: String) async throws -> ModelInstallState {
        try await wait(for: id) {
            switch $0 {
            case .installed, .failed: true
            default: false
            }
        }
    }
}

@MainActor @Test func installDownloadsVerifiesAndInstalls() async throws {
    let fixture = Fixture()
    let store = try fixture.store()
    #expect(store.state(for: "kokoro") == .notInstalled(bytes: 10))
    #expect(store.directory(for: "kokoro") == nil)
    store.install("kokoro")
    let state = try await store.settle("kokoro")
    let directory = try #require(store.directory(for: "kokoro"))
    #expect(state == .installed(directory))
    #expect(FileManager.default.subpaths(atPath: directory.path)?.sorted() == [".installed", "a.bin", "b.bin"])
}

@MainActor @Test func wrongBodyFailsWithChecksumMismatch() async throws {
    let fixture = Fixture()
    fixture.serve("b.bin", .init(body: Data("zzzzzz".utf8)))
    let store = try fixture.store()
    store.install("kokoro")
    #expect(try await store.settle("kokoro") == .failed(.checksumMismatch(path: "b.bin")))
}

@MainActor @Test func httpErrorFailsWithoutKeepingTheBody() async throws {
    let fixture = Fixture()
    fixture.serve("b.bin", .init(status: 404, body: Data("missing".utf8)))
    let store = try fixture.store()
    store.install("kokoro")
    #expect(try await store.settle("kokoro") == .failed(.http(status: 404, path: "b.bin")))
    #expect(!exists(try fixture.box.files().stagingDirectory(fixture.pack).appending(path: "b.bin")))
}

@MainActor @Test func secondInstallWhileDownloadingIsIgnored() async throws {
    let fixture = Fixture(delay: 0.1)
    let store = try fixture.store()
    store.install("kokoro")
    store.install("kokoro")
    _ = try await store.settle("kokoro")
    store.install("kokoro")
    #expect(store.directory(for: "kokoro") != nil)
    #expect(fixture.requests == ["a.bin", "b.bin"])
}

@MainActor @Test func concurrentPacksKeepSeparateProgress() async throws {
    let one = Fixture(id: "one", delay: 0.05)
    let two = Fixture(id: "two", delay: 0.1)
    let store = try one.store(packs: [one.pack, two.pack])
    store.install("one")
    store.install("two")
    for id in ["one", "two"] {
        try await store.wait(for: id) {
            if case .downloading(let completed, let total, _) = $0 { #expect(completed <= total && total == 10) }
            if case .installed = $0 { return true }
            return false
        }
    }
    #expect(one.requests == ["a.bin", "b.bin"])
    #expect(two.requests == ["a.bin", "b.bin"])
}

@MainActor @Test func removeDuringDownloadCancelsAndForgets() async throws {
    let fixture = Fixture(delay: 0.3)
    let store = try fixture.store()
    let files = try fixture.box.files()
    try write(Data("x".utf8), to: files.cacheDirectory(fixture.pack).appending(path: "compiled"))
    store.install("kokoro")
    try await Task.sleep(for: .milliseconds(50))
    store.remove("kokoro")
    #expect(store.state(for: "kokoro") == .notInstalled(bytes: 10))
    try await Task.sleep(for: .milliseconds(500))
    #expect(store.state(for: "kokoro") == .notInstalled(bytes: 10))
    #expect(!exists(files.stagingDirectory(fixture.pack)))
    #expect(!exists(files.cacheDirectory(fixture.pack)))
}

@MainActor @Test func cancelPausesAndInstallFinishesLater() async throws {
    let fixture = Fixture(delay: 0.2)
    let store = try fixture.store()
    store.install("kokoro")
    try await Task.sleep(for: .milliseconds(50))
    store.cancel("kokoro")
    #expect(store.state(for: "kokoro") == .paused(completed: 0, total: 10))
    try await Task.sleep(for: .milliseconds(300))
    #expect(store.state(for: "kokoro") == .paused(completed: 0, total: 10))
    store.install("kokoro")
    _ = try await store.settle("kokoro")
    #expect(store.directory(for: "kokoro") != nil)
}

@MainActor @Test func interruptedDownloadFailsAndCanBeRetried() async throws {
    let fixture = Fixture()
    fixture.serve("b.bin", .init(body: fixture.contents["b.bin"]!, breakAfter: 2))
    let store = try fixture.store()
    store.install("kokoro")
    let failed = try await store.settle("kokoro")
    guard case .failed(.network) = failed else {
        Issue.record("Expected a network failure, got \(failed)")
        return
    }
    fixture.serve("b.bin", .init(body: fixture.contents["b.bin"]!))
    store.install("kokoro")
    _ = try await store.settle("kokoro")
    #expect(store.directory(for: "kokoro") != nil)
}

@MainActor @Test func relaunchAfterLostTasksResumesOnlyMissingFiles() async throws {
    let fixture = Fixture()
    let files = try fixture.box.files()
    try write(fixture.contents["a.bin"]!, to: files.stagingDirectory(fixture.pack).appending(path: "a.bin"))
    try files.verify(fixture.pack.files[0], of: fixture.pack)
    let store = try fixture.store()
    try await store.wait(for: "kokoro") { $0 == .paused(completed: 4, total: 10) }
    store.install("kokoro")
    _ = try await store.settle("kokoro")
    #expect(fixture.requests == ["b.bin"])
}

@MainActor @Test func relaunchVerifiesFilesThatArrivedWithoutAStamp() async throws {
    let fixture = Fixture()
    let files = try fixture.box.files()
    try write(fixture.contents["a.bin"]!, to: files.stagingDirectory(fixture.pack).appending(path: "a.bin"))
    let store = try fixture.store()
    store.install("kokoro")
    _ = try await store.settle("kokoro")
    #expect(store.directory(for: "kokoro") != nil)
    #expect(fixture.requests == ["b.bin"])
}

@MainActor @Test func installedPackLoadsWithoutNetwork() throws {
    let fixture = Fixture()
    let files = try fixture.box.files()
    for (path, data) in fixture.contents {
        try write(data, to: files.stagingDirectory(fixture.pack).appending(path: path))
    }
    try files.finalize(fixture.pack)
    let store = try fixture.store()
    #expect(store.state(for: "kokoro") == .installed(files.installDirectory(fixture.pack)))
    #expect(fixture.requests.isEmpty)
}

@MainActor @Test func insufficientSpaceFailsBeforeAnyRequest() throws {
    let fixture = Fixture()
    let store = try fixture.store(capacity: 0)
    store.install("kokoro")
    #expect(store.state(for: "kokoro") == .failed(.insufficientSpace(required: 12)))
    #expect(!store.hasPartialDownload("kokoro"))
    #expect(fixture.requests.isEmpty)
}

@MainActor @Test func unusableResumeDataFallsBackToThePermanentLink() async throws {
    let fixture = Fixture()
    let files = try fixture.box.files()
    try write(Data("stale".utf8), to: files.stagingDirectory(fixture.pack).appending(path: "b.bin.resume"))
    let store = try fixture.store()
    store.install("kokoro")
    _ = try await store.settle("kokoro")
    #expect(store.directory(for: "kokoro") != nil)
}

/// An event a task reported just before it was cancelled, still waiting on the main queue.
@MainActor @Test(arguments: [DownloadEvent.Kind.progress(written: 2), .finished])
func eventsQueuedBeforeRemoveDoNotReviveTheDownload(kind: DownloadEvent.Kind) async throws {
    let fixture = Fixture()
    let store = try fixture.store()
    store.remove("kokoro")
    store.handle(DownloadEvent(task: "kokoro/\(fixture.pack.revision)/a.bin", identifier: 999, kind: kind))
    try await Task.sleep(for: .milliseconds(100))
    #expect(store.state(for: "kokoro") == .notInstalled(bytes: 10))
}

@MainActor @Test func progressQueuedBeforeCancelDoesNotReviveTheDownload() async throws {
    let fixture = Fixture(delay: 0.2)
    let store = try fixture.store()
    store.install("kokoro")
    try await Task.sleep(for: .milliseconds(50))
    store.cancel("kokoro")
    store.handle(
        DownloadEvent(
            task: "kokoro/\(fixture.pack.revision)/a.bin", identifier: 999,
            kind: .progress(written: 2)))
    #expect(store.state(for: "kokoro") == .paused(completed: 0, total: 10))
}

@MainActor @Test func resumingWhileAFileIsStillBeingCheckedInstalls() async throws {
    let box = Sandbox()
    // Large enough that hashing is still running when the download is cancelled and resumed.
    let pack = makePack(["big.bin": Data(count: 256 << 20)])
    let files = try box.files()
    try write(Data(count: 256 << 20), to: files.stagingDirectory(pack).appending(path: "big.bin"))
    let store = ModelStore(packs: [pack], files: files, configuration: .ephemeral)
    store.install("kokoro")
    try await Task.sleep(for: .milliseconds(20))
    store.cancel("kokoro")
    store.install("kokoro")
    _ = try await store.settle("kokoro")
    #expect(store.directory(for: "kokoro") != nil)
}

@MainActor @Test func completionHandlerSetAfterTheEventsArrivedIsStillCalled() async throws {
    let store = try Fixture().store()
    store.sessionDidFinishEvents()
    var called = false
    store.backgroundEventsCompletion = { called = true }
    #expect(called)
}

@MainActor @Test func progressDoesNotReReadCheckedFilesFromDisk() async throws {
    let fixture = Fixture(delay: 10)
    let files = try fixture.box.files()
    let a = files.stagingDirectory(fixture.pack).appending(path: "a.bin")
    try write(fixture.contents["a.bin"]!, to: a)
    try files.verify(fixture.pack.files[0], of: fixture.pack)
    let store = try fixture.store()
    store.install("kokoro")
    // The request for b.bin shows the install has already looked at what is staged.
    while fixture.requests.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
    // With the stamp gone, only what the store remembers can still count a.bin.
    try FileManager.default.removeItem(atPath: a.path + ".verified")
    // Past the one-second window, so this event is published.
    try await Task.sleep(for: .milliseconds(1100))
    store.handle(
        DownloadEvent(
            task: "kokoro/\(fixture.pack.revision)/b.bin", identifier: 999,
            kind: .progress(written: 2)))
    guard case .downloading(let completed, _, _) = store.state(for: "kokoro") else {
        Issue.record("Not downloading: \(store.state(for: "kokoro"))")
        return
    }
    #expect(completed == 6)
    store.cancel("kokoro")
}

/// The session also reports "events delivered" on a launch where no handler is waiting.
@MainActor @Test func anEarlierDeliveryDoesNotReleaseALaterHandlerEarly() throws {
    let fixture = Fixture()
    let store = try fixture.store()
    store.sessionDidFinishEvents()
    store.handle(
        DownloadEvent(
            task: "kokoro/\(fixture.pack.revision)/a.bin", identifier: 999,
            kind: .progress(written: 1)))
    var called = false
    store.backgroundEventsCompletion = { called = true }
    #expect(!called)
    store.sessionDidFinishEvents()
    #expect(called)
}

/// A task can report its end just before the cancel, with the event still on the main queue.
@MainActor @Test(arguments: [DownloadEvent.Kind.failed(.network("lost")), .finished, .interrupted])
func eventsQueuedBeforeCancelLeaveTheDownloadPaused(kind: DownloadEvent.Kind) async throws {
    let fixture = Fixture(delay: 1)
    let store = try fixture.store()
    let files = try fixture.box.files()
    store.install("kokoro")
    store.cancel("kokoro")
    // Everything is on disk, so accepting the event would even install the pack.
    for (path, data) in fixture.contents {
        try write(data, to: files.stagingDirectory(fixture.pack).appending(path: path))
    }
    store.handle(DownloadEvent(task: "kokoro/\(fixture.pack.revision)/a.bin", identifier: 999, kind: kind))
    try await Task.sleep(for: .milliseconds(200))
    #expect(store.state(for: "kokoro") == .paused(completed: 0, total: 10))
}

enum LaterActivity: CaseIterable { case event, restart }

/// The system's handler is owed once its events arrived, whatever happens while files are checked.
@MainActor @Test(arguments: LaterActivity.allCases)
func aPendingCompletionSurvivesLaterActivity(activity: LaterActivity) async throws {
    let box = Sandbox()
    let big = Data(count: 128 << 20)
    let pack = makePack(["big.bin": big])
    let files = try box.files()
    try write(big, to: files.stagingDirectory(pack).appending(path: "big.bin"))
    let store = ModelStore(packs: [pack], files: files, configuration: .ephemeral)
    store.install("kokoro")
    while store.verifying.isEmpty { try await Task.sleep(for: .milliseconds(1)) }
    var called = false
    store.sessionDidFinishEvents()
    store.backgroundEventsCompletion = { called = true }
    #expect(!called)
    switch activity {
    case .event:
        store.handle(
            DownloadEvent(
                task: "kokoro/\(pack.revision)/big.bin", identifier: 999,
                kind: .progress(written: 1)))
    case .restart:
        store.cancel("kokoro")
        store.install("kokoro")
    }
    _ = try await store.settle("kokoro")
    while !store.verifying.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
    #expect(called)
}

@MainActor @Test(arguments: [false, true])
func removingPartialDownloadReclaimsStagingAfterPauseOrFailure(fail: Bool) throws {
    let fixture = Fixture()
    let staging = try fixture.box.files().stagingDirectory(fixture.pack)
    try write(fixture.contents["a.bin"]!, to: staging.appending(path: "a.bin"))
    let store = try fixture.store(capacity: 0)
    if fail { store.install("kokoro") }
    #expect(store.hasPartialDownload("kokoro"))
    store.remove("kokoro")
    #expect(!store.hasPartialDownload("kokoro"))
    #expect(store.state(for: "kokoro") == .notInstalled(bytes: fixture.pack.totalBytes))
}

@MainActor @Test func resumedCheckFinishesAfterLastDownloadEntersVerification() async throws {
    let fixture = Fixture()
    let pack = makePack(["a.bin": Data("aaaa".utf8)])
    let staging = try fixture.box.files().stagingDirectory(pack)
    try write(Data("aaaa".utf8), to: staging.appending(path: "a.bin"))
    let store = try fixture.store(packs: [pack])
    let event = DownloadEvent(task: "kokoro/\(pack.revision)/a.bin", identifier: 999, kind: .finished)
    // Keep the original check in flight on the main actor. Replaying the delivery
    // enters Checking without starting a second hash that could finalize the pack.
    store.handle(event)
    store.cancel("kokoro")
    store.install("kokoro")
    store.handle(event)
    #expect(store.state(for: "kokoro") == .verifying)
    _ = try await store.settle("kokoro")
    #expect(store.directory(for: "kokoro") != nil)
}
