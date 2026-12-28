import Foundation
import KoroBindings
import Synchronization
import Testing

@testable import Koro

/// Answers for the addresses of one test, which all begin with a host of its own.
private final class Server: URLProtocol, @unchecked Sendable {
    struct Reply { var status = 200; var body = Data(); var isHeld = false; var breaks = false }
    static let replies = Mutex<[String: Reply]>([:])
    static let asked = Mutex<[String]>([])

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let url = request.url!
        Self.asked.withLock { $0.append(url.absoluteString) }
        let reply = Self.replies.withLock { $0[url.absoluteString] } ?? Reply(status: 404)
        let length = ["Content-Length": String(reply.body.count)]
        client?.urlProtocol(
            self, didReceive: HTTPURLResponse(url: url, statusCode: reply.status, httpVersion: "HTTP/1.1", headerFields: length)!,
            cacheStoragePolicy: .notAllowed)
        if reply.isHeld { return }
        client?.urlProtocol(self, didLoad: reply.breaks ? reply.body.prefix(1) : reply.body)
        if reply.breaks {
            client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost))
        } else {
            client?.urlProtocolDidFinishLoading(self)
        }
    }
    override func stopLoading() {}
}

/// A model of two files. A file is right when it begins with "right".
private final class FakeModels: KoroModelsProtocol {
    struct State { var waits = false; var holdsLoad = false; var holdsDelete = false; var log: [String] = []; var loaded: Set<String> = []; var isInstalled = false; var isInUse = false; var free: UInt64 = 0 }
    let state = Mutex(State())
    let host = UUID().uuidString.lowercased()
    var files: [ModelFile] { ["a", "b"].map { ModelFile(path: $0, url: "https://\(host)/\($0)", size: 10) } }

    func names() -> [String] { ["phonon"] }
    func voices() -> [Voice] { [] }
    func speeds(voice: String) -> [Double] { [1] }
    func engines() -> [String] { state.withLock { $0.isInstalled ? ["phonon"] : [] } }
    func state(name: String) -> ModelState {
        state.withLock {
            $0.isInstalled ? .installed(size: 20, isOld: false) : .missing(loaded: UInt64($0.loaded.count) * 10, size: 20)
        }
    }
    func load(name: String, free: UInt64) throws -> [ModelFile] {
        guard free >= 20 else { throw ModelsError.NoSpace(needed: 20) }
        let missing = state.withLock { state in
            state.log.append("load")
            return state.isInstalled ? [] : files.filter { !state.loaded.contains($0.url) }
        }
        while state.withLock({ $0.holdsLoad }) { usleep(1000) }
        return missing
    }
    func arrived(name: String, url: String, file: String) throws {
        let content = try String(contentsOfFile: file, encoding: .utf8)
        state.withLock { $0.log.append("check") }
        while state.withLock({ $0.waits }) { usleep(1000) }
        guard content.hasPrefix("right") else { throw ModelsError.Damaged(path: url) }
        state.withLock {
            $0.loaded.insert(url)
            if $0.loaded.count == 2 { $0.isInstalled = true }
        }
    }
    func deleteModel(name: String) throws {
        while state.withLock({ $0.holdsDelete }) { usleep(1000) }
        try state.withLock {
            if $0.isInUse { throw ModelsError.InUse }
            $0 = State(log: $0.log + ["delete"])
        }
    }
}

@MainActor @Suite(.timeLimit(.minutes(1))) struct ModelsModelTests {
    private let core = FakeModels()

    private func model(free: UInt64 = 100) -> ModelsModel {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [Server.self]
        return ModelsModel(core, ModelsModel.Facts(core), configuration: configuration, parts: .temporaryDirectory.appending(path: core.host)) { free }
    }

    private func serve(_ file: String, _ content: String = "right 5678", status: Int = 200, isHeld: Bool = false, breaks: Bool = false) {
        let reply = Server.Reply(status: status, body: Data(content.utf8), isHeld: isHeld, breaks: breaks)
        Server.replies.withLock { $0["https://\(core.host)/\(file)"] = reply }
    }

    private func asked() -> [String] {
        Server.asked.withLock { all in all.filter { $0.contains(core.host) }.map { String($0.suffix(1)) }.sorted() }
    }

    private func reaches(_ model: ModelsModel, _ fits: @escaping @MainActor (ModelsModel.Status) -> Bool) async {
        _ = await appears { model.statuses["phonon"].flatMap { fits($0) ? $0 : nil } }
    }

    private func isInstalled(_ status: ModelsModel.Status) -> Bool { status == .installed(size: 20, isOld: false) }
    private func isFailed(_ status: ModelsModel.Status) -> Bool { if case .failed = status { true } else { false } }

    @Test func aModelIsLoadedAndTheEnginesAreTold() async {
        serve("a")
        serve("b")
        let model = model()
        var engines: [String]?
        model.enginesChanged = { engines = $0 }
        await reaches(model) { $0 == .missing(size: 20) }
        model.load("phonon")
        model.load("phonon")
        await reaches(model, isInstalled)
        while engines != ["phonon"] { await Task.yield() }
        #expect(asked() == ["a", "b"])
    }

    @Test func aDamagedFileFailsAndOnlyItIsLoadedAgain() async {
        serve("a")
        serve("b", "wrong 5678")
        let model = model()
        model.load("phonon")
        await reaches(model, isFailed)
        // The other one can still be on its way.
        core.state.withLock { _ = $0.loaded.insert("https://\(core.host)/a") }
        serve("b")
        model.load("phonon")
        await reaches(model, isInstalled)
        #expect(asked().filter { $0 == "b" }.count == 2)
    }

    @Test func anErrorOfTheServerIsNoFile() async {
        serve("a", status: 503)
        serve("b", status: 503)
        let model = model()
        model.load("phonon")
        await reaches(model, isFailed)
        #expect(core.state.withLock { $0.loaded.isEmpty })
    }

    @Test func aBrokenConnectionCanBeTriedAgain() async {
        serve("a", breaks: true)
        serve("b", breaks: true)
        let model = model()
        model.load("phonon")
        await reaches(model, isFailed)
        serve("a")
        serve("b")
        model.load("phonon")
        await reaches(model, isInstalled)
    }

    @Test func aPauseKeepsTheFilesThatCame() async {
        serve("a")
        serve("b", isHeld: true)
        let model = model()
        model.load("phonon")
        while core.state.withLock({ $0.loaded.isEmpty }) { await Task.yield() }
        model.pause("phonon")
        await reaches(model) { $0 == .paused(loaded: 10, size: 20) }
        serve("b")
        model.load("phonon")
        await reaches(model, isInstalled)
        #expect(asked() == ["a", "b", "b"])
    }

    @Test func aDeletedModelDoesNotComeBack() async throws {
        serve("a", isHeld: true)
        serve("b", isHeld: true)
        let model = model()
        model.load("phonon")
        while asked().count < 2 { await Task.yield() }
        try await model.delete("phonon")
        await reaches(model) { $0 == .missing(size: 20) }
    }

    @Test func aModelInUseStaysAndSaysWhy() async throws {
        core.state.withLock { $0 = .init(isInstalled: true, isInUse: true) }
        let model = model()
        await #expect(throws: ModelsError.InUse) { try await model.delete("phonon") }
        await reaches(model, isInstalled)
    }

    @Test func withoutSpaceNothingIsAskedFor() async {
        let model = model(free: 19)
        model.load("phonon")
        await reaches(model, isFailed)
        #expect(asked().isEmpty)
    }

    @Test func aModelThatIsWholeAfterAPauseIsToldToThePlayer() async {
        serve("b")
        core.state.withLock {
            $0.loaded = ["https://\(core.host)/a"]
            $0.waits = true
        }
        let model = model()
        var engines: [String]?
        model.enginesChanged = { engines = $0 }
        model.load("phonon")
        while core.state.withLock({ $0.log.last != "check" }) { await Task.yield() }
        model.pause("phonon")
        core.state.withLock { $0.waits = false }
        await reaches(model, isInstalled)
        while engines != ["phonon"] { await Task.yield() }
    }

    @Test func aPartOfAFileCanBeResumedAndDeleted() async throws {
        let folder = URL.temporaryDirectory.appending(path: core.host).appending(path: "phonon")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("part".utf8).write(to: folder.appending(path: "a"))
        let model = model()
        await reaches(model) { $0 == .paused(loaded: 0, size: 20) }
        try await model.delete("phonon")
        await reaches(model) { $0 == .missing(size: 20) }
    }

    /// The system was still loading when the app was started again.
    @Test func aFileThatComesWhileTheMissingOnesAreCountedIsNotLoadedAgain() async {
        serve("a")
        serve("b")
        let model = model()
        await reaches(model) { $0 == .missing(size: 20) }
        core.state.withLock { $0.holdsLoad = true }
        model.load("phonon")
        while core.state.withLock({ $0.log != ["load"] }) { await Task.yield() }
        model.loader.start("https://\(core.host)/a", of: "phonon")
        while core.state.withLock({ $0.loaded.isEmpty }) { await Task.yield() }
        try? await Task.sleep(for: .milliseconds(50))
        core.state.withLock { $0.holdsLoad = false }
        await reaches(model, isInstalled)
        #expect(asked() == ["a", "b"])
    }

    @Test func aNewDownloadWaitsForTheDeletion() async throws {
        serve("a")
        serve("b")
        core.state.withLock { $0.holdsDelete = true }
        let model = model()
        async let deletion: Void = model.delete("phonon")
        await reaches(model) { $0 == .checking }
        model.load("phonon")
        try await Task.sleep(for: .milliseconds(100))
        #expect(core.state.withLock { $0.log }.isEmpty)
        core.state.withLock { $0.holdsDelete = false }
        try await deletion
        await reaches(model, isInstalled)
        #expect(core.state.withLock { $0.log }.prefix(2) == ["delete", "load"])
    }

    /// The system still loads for an earlier run of the app, and the user deletes before that is found.
    @Test func aDeletedModelIsNotTakenOverFromAnEarlierRun() async throws {
        serve("a", isHeld: true)
        let model = model()
        model.loader.start("https://\(core.host)/a", of: "phonon")
        try await model.delete("phonon")
        try await Task.sleep(for: .milliseconds(100))
        #expect(core.state.withLock { $0.log.last } == "delete")
        #expect(model.statuses["phonon"] == .missing(size: 20))
        #expect(await model.loader.adopt().isEmpty)
    }

    @Test func whoAsksLateHearsOfAModelThatIsHere() async {
        core.state.withLock { $0.isInstalled = true }
        let model = model()
        await reaches(model, isInstalled)
        var engines: [String]?
        model.enginesChanged = { engines = $0 }
        while engines != ["phonon"] { await Task.yield() }
    }
}
