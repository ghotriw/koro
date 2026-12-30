import Foundation
import KoroBindings
import Synchronization

/// Loads the files of models, also while the app is not there: the system goes on by itself and starts the app when it is
/// done. It knows no rule. A file is known by its address, and its task carries the name of the model.
nonisolated final class ModelLoader: NSObject, URLSessionDownloadDelegate {
    enum Event: Sendable, Equatable {
        case progress(bytes: UInt64)
        /// It is checked and in its place.
        case arrived
        case failed(String)
        /// The system ended it, such as when the user threw the app out.
        case interrupted
    }

    private struct State {
        /// By their addresses.
        var tasks: [String: URLSessionTask] = [:]
        /// Those that were ended here. What they still tell is old.
        var ended: Set<Int> = []
        /// Those that go on from an earlier part. Its link can be too old, so each gets one more try from the start.
        var resumed: Set<Int> = []
        /// The addresses of files that are checked and in their place. Whoever asked for them before that was told does not get them twice.
        var arrived: Set<String> = []
        /// The tasks whose file is being checked. There is nothing left to cancel, and the system would never answer that.
        var checking: Set<Int> = []
    }

    private let state = Mutex(State())
    private let take: @Sendable (_ model: String, _ url: String, _ file: String) throws -> Void
    private let tell: @Sendable (_ model: String, _ url: String, Event) -> Void
    /// Where parts of files are noted, to go on from.
    private let parts: URL
    private let (delivered, delivery) = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
    private let session = Mutex<URLSession?>(nil)

    /// `take` gets each file before the system deletes it, away from the main thread. Events are told in their order.
    init(
        _ configuration: URLSessionConfiguration, parts: URL,
        take: @escaping @Sendable (_ model: String, _ url: String, _ file: String) throws -> Void,
        tell: @escaping @Sendable (_ model: String, _ url: String, Event) -> Void
    ) {
        (self.parts, self.take, self.tell) = (parts, take, tell)
        super.init()
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        let session = URLSession(configuration: configuration, delegate: self, delegateQueue: queue)
        self.session.withLock { $0 = session }
    }

    /// The models with files that the system still loads for an earlier run of the app.
    func adopt() async -> Set<String> {
        guard let tasks = await session.withLock({ $0 })?.allTasks else { return [] }
        return state.withLock { state in
            for task in tasks where task.state == .running || task.state == .suspended {
                guard let url = task.url, state.tasks[url] == nil, !state.ended.contains(task.taskIdentifier) else { continue }
                state.tasks[url] = task
                // The app can have ended before it had begun.
                if task.state == .suspended { task.resume() }
            }
            return Set(state.tasks.values.compactMap(\.taskDescription))
        }
    }

    /// Does nothing for a file that is on its way or came already.
    func start(_ url: String, of model: String) { state.withLock { start(url, of: model, &$0) } }

    private func start(_ url: String, of model: String, _ state: inout State) {
        guard state.tasks[url] == nil, !state.arrived.contains(url), let address = URL(string: url),
            let session = session.withLock({ $0 })
        else { return }
        let part = part(of: url, model)
        let data = try? Data(contentsOf: part)
        try? FileManager.default.removeItem(at: part)
        let task: URLSessionDownloadTask
        // For other data `URLSession` ends the app.
        if let data, (try? PropertyListSerialization.propertyList(from: data, format: nil)) is [String: Any] {
            task = session.downloadTask(withResumeData: data)
            state.resumed.insert(task.taskIdentifier)
        } else {
            task = session.downloadTask(with: address)
        }
        task.taskDescription = model
        state.tasks[url] = task
        task.resume()
    }

    /// Puts a new task in the place of one that went on from a part and failed: its link can have been too old. In one step, so
    /// that a pause ends either of them. False if the task is another one's or was ended here.
    private func startAnew(_ task: URLSessionTask) -> Bool {
        state.withLock { state in
            guard let model = task.taskDescription, let url = task.url, state.resumed.contains(task.taskIdentifier),
                !state.ended.contains(task.taskIdentifier), state.tasks[url]?.taskIdentifier == task.taskIdentifier
            else { return false }
            state.ended.insert(task.taskIdentifier)
            state.tasks[url] = nil
            start(url, of: model, &state)
            return true
        }
    }

    /// Whether a part of a file is noted, to go on from.
    func hasParts(_ model: String) -> Bool {
        let found = try? FileManager.default.contentsOfDirectory(atPath: parts.appending(path: model).path(percentEncoded: false))
        return found?.isEmpty == false
    }

    /// Ends what is on its way for a model, at once. When it returns it is noted how far it was, or that is forgotten too.
    func stop(_ model: String, keepsParts: Bool) async {
        let tasks = state.withLock { state in
            var tasks = state.tasks.filter { $0.value.taskDescription == model }
            // A file that is being checked is kept too, and told of.
            if keepsParts { tasks = tasks.filter { !state.checking.contains($0.value.taskIdentifier) } }
            for (url, task) in tasks {
                state.ended.insert(task.taskIdentifier)
                state.tasks[url] = nil
            }
            if !keepsParts { state.arrived = [] }
            return tasks
        }
        // All at once: what goes on until its turn comes would be loaded for nothing.
        await withTaskGroup { group in
            for (url, task) in tasks {
                if keepsParts, let task = task as? URLSessionDownloadTask {
                    group.addTask { await self.cancel(task, of: url, model) }
                } else {
                    task.cancel()
                }
            }
        }
        if !keepsParts { try? FileManager.default.removeItem(at: parts.appending(path: model)) }
    }

    /// Returns once it is noted how far the task was. One that ended at the same moment never gets an answer, so not later than
    /// after a second.
    private func cancel(_ task: URLSessionDownloadTask, of url: String, _ model: String) async {
        // Use the callback so a missing reply cannot strand an async cancellation.
        let answers = AsyncStream<Void> { answer in
            task.cancel { [self] data in
                keep(data, of: url, model)
                answer.finish()
            }
            let limit = Task {
                try await Task.sleep(for: .seconds(1))
                answer.finish()
            }
            answer.onTermination = { _ in limit.cancel() }
        }
        for await _ in answers {}
    }

    /// Returns when the system has told all it had for an app that it started for that.
    func waitForDelivery() async { for await _ in delivered { return } }

    // MARK: - What the system tells

    /// None for one that was ended here.
    private func isCurrent(_ task: URLSessionTask, ends: Bool = false) -> (model: String, url: String)? {
        state.withLock { state in
            guard let model = task.taskDescription, let url = task.url, !state.ended.contains(task.taskIdentifier) else { return nil }
            if let current = state.tasks[url], current.taskIdentifier != task.taskIdentifier { return nil }
            if ends {
                state.tasks[url] = nil
                state.ended.insert(task.taskIdentifier)
            }
            return (model, url)
        }
    }

    func urlSession(
        _ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData: Int64, totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        guard let (model, url) = isCurrent(downloadTask) else { return }
        tell(model, url, .progress(bytes: UInt64(max(0, totalBytesWritten))))
    }

    /// The file is gone when this returns.
    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        guard let (model, url) = isCurrent(downloadTask) else { return }
        let status = (downloadTask.response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            if startAnew(downloadTask) { return }
            if isCurrent(downloadTask, ends: true) != nil { tell(model, url, .failed("The server answered \(status).")) }
            return
        }
        do {
            // It counts as on its way until it is in its place. Even if it is ended meanwhile, it is told that it came.
            state.withLock { _ = $0.checking.insert(downloadTask.taskIdentifier) }
            defer { state.withLock { _ = $0.checking.remove(downloadTask.taskIdentifier) } }
            try take(model, url, location.path(percentEncoded: false))
            // The core drops the file of a model that was deleted meanwhile.
            state.withLock { if !$0.ended.contains(downloadTask.taskIdentifier) { $0.arrived.insert(url) } }
            _ = isCurrent(downloadTask, ends: true)
            tell(model, url, .arrived)
        } catch {
            guard isCurrent(downloadTask, ends: true) != nil else { return }
            tell(model, url, .failed(error.text))
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        guard let error = error as NSError? else { return }
        let isCancelled = error.domain == NSURLErrorDomain && error.code == NSURLErrorCancelled
        if !isCancelled, startAnew(task) { return }
        guard let (model, url) = isCurrent(task, ends: true) else { return }
        keep(error.userInfo[NSURLSessionDownloadTaskResumeData] as? Data, of: url, model)
        tell(model, url, isCancelled ? .interrupted : .failed(error.localizedDescription))
    }

    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) { delivery.yield() }

    // MARK: - Parts

    private func part(of url: String, _ model: String) -> URL {
        // The end of the address names the file.
        let name = String(url.map { $0.isLetter || $0.isNumber ? $0 : "_" }.suffix(200))
        return parts.appending(path: model).appending(path: name)
    }

    private func keep(_ data: Data?, of url: String, _ model: String) {
        guard let data else { return }
        let part = part(of: url, model)
        try? FileManager.default.createDirectory(at: part.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: part, options: .atomic)
    }
}

extension URLSessionTask {
    fileprivate nonisolated var url: String? { originalRequest?.url?.absoluteString }
}
