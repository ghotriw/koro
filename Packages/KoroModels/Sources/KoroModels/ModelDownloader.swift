import Foundation

struct DownloadEvent: Sendable {
    enum Kind: Sendable {
        case progress(written: Int64)
        case finished
        case failed(ModelStoreError)
        /// The system cancelled the task, for example after the user force-quit the app.
        case interrupted
    }
    /// `<id>/<revision>/<path>`
    let task: String
    let identifier: Int
    let kind: Kind
}

/// Owns the `URLSession`. Tasks are identified by `taskDescription`, so tasks a background
/// session kept running across launches are handled like new ones.
final class ModelDownloader: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    struct Target: Sendable {
        let url: URL
        let destination: URL
        var resume: URL { URL(filePath: destination.path + ".resume") }
    }

    private let target: @Sendable (String) -> Target?
    private let events: @Sendable (DownloadEvent) -> Void
    private let finishedEvents: @Sendable () -> Void
    private var session: URLSession!

    private let lock = NSLock()
    /// The current task for each file.
    private var live: [String: URLSessionTask] = [:]
    /// Tasks cancelled here; whatever they still report is ignored.
    private var discarded: Set<Int> = []
    /// Tasks continuing from resume data, which get one retry from the permanent link.
    private var resumed: Set<Int> = []

    init(
        configuration: URLSessionConfiguration,
        target: @escaping @Sendable (String) -> Target?,
        events: @escaping @Sendable (DownloadEvent) -> Void,
        finishedEvents: @escaping @Sendable () -> Void
    ) {
        self.target = target
        self.events = events
        self.finishedEvents = finishedEvents
        super.init()
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        session = URLSession(configuration: configuration, delegate: self, delegateQueue: queue)
    }

    /// Picks up tasks the system is still running and returns their descriptions.
    func adopt() async -> [String] {
        adopt(await session.allTasks)
    }

    /// A task for a file no pack lists any more, such as one started before an update pinned
    /// another revision, is cancelled: it could never be stored, so it would stay live for good.
    func adopt(_ tasks: [URLSessionTask]) -> [String] {
        lock.withLock {
            for task in tasks where task.state == .running || task.state == .suspended {
                guard let name = task.taskDescription, live[name] == nil,
                    !discarded.contains(task.taskIdentifier)
                else { continue }
                guard target(name) != nil else {
                    discarded.insert(task.taskIdentifier)
                    task.cancel()
                    continue
                }
                live[name] = task
            }
            return Array(live.keys)
        }
    }

    func isActive(_ task: String) -> Bool { lock.withLock { live[task] != nil } }

    func isDiscarded(_ identifier: Int) -> Bool { lock.withLock { discarded.contains(identifier) } }

    func hasTasks(packID: String) -> Bool {
        lock.withLock { live.keys.contains { $0.hasPrefix(packID + "/") } }
    }

    func start(_ name: String) {
        guard let target = target(name) else { return }
        try? FileManager.default.createDirectory(
            at: target.destination.deletingLastPathComponent(),
            withIntermediateDirectories: true)
        lock.withLock {
            guard live[name] == nil else { return }
            let task: URLSessionDownloadTask
            let data = try? Data(contentsOf: target.resume)
            try? FileManager.default.removeItem(at: target.resume)
            // URLSession raises an exception, not an error, for data that is not a dictionary.
            if let data, (try? PropertyListSerialization.propertyList(from: data, format: nil)) is [String: Any] {
                task = session.downloadTask(withResumeData: data)
                resumed.insert(task.taskIdentifier)
            } else {
                task = session.downloadTask(with: target.url)
            }
            task.taskDescription = name
            live[name] = task
            task.resume()
        }
    }

    func cancel(packID: String, keepingResumeData: Bool) {
        let cancelled: [(String, URLSessionTask)] = lock.withLock {
            let matching = live.filter { $0.key.hasPrefix(packID + "/") }
            for (name, task) in matching {
                discarded.insert(task.taskIdentifier)
                live[name] = nil
            }
            return matching.map { ($0.key, $0.value) }
        }
        for (name, task) in cancelled {
            guard keepingResumeData, let download = task as? URLSessionDownloadTask,
                let resume = target(name)?.resume
            else {
                task.cancel()
                continue
            }
            // Does nothing if the staging folder is gone by now.
            download.cancel { data in try? data?.write(to: resume, options: .atomic) }
        }
    }

    // MARK: Delegate

    /// Ignores tasks that were cancelled or replaced. Call with the lock held.
    private func name(of task: URLSessionTask) -> String? {
        guard let name = task.taskDescription, !discarded.contains(task.taskIdentifier) else { return nil }
        if let current = live[name], current.taskIdentifier != task.taskIdentifier { return nil }
        return name
    }

    private func send(_ kind: DownloadEvent.Kind, _ name: String, _ task: URLSessionTask) {
        events(DownloadEvent(task: name, identifier: task.taskIdentifier, kind: kind))
    }

    func urlSession(
        _ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64
    ) {
        guard let name = lock.withLock({ name(of: downloadTask) }) else { return }
        send(.progress(written: totalBytesWritten), name, downloadTask)
    }

    /// The temporary file disappears when this returns, so it is moved right here.
    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        var outcome: DownloadEvent.Kind?
        var retry = false
        // Under the lock so that a concurrent remove cannot be followed by a move.
        let name: String? = lock.withLock {
            guard let name = name(of: downloadTask), let target = target(name) else { return nil }
            let status = (downloadTask.response as? HTTPURLResponse)?.statusCode ?? 0
            live[name] = nil
            let wasResumed = resumed.remove(downloadTask.taskIdentifier) != nil
            guard (200..<300).contains(status) else {
                if wasResumed {
                    retry = true
                } else {
                    let path = name.split(separator: "/").dropFirst(2).joined(separator: "/")
                    outcome = .failed(.http(status: status, path: path))
                }
                return name
            }
            do {
                let manager = FileManager.default
                try manager.createDirectory(
                    at: target.destination.deletingLastPathComponent(),
                    withIntermediateDirectories: true)
                if manager.fileExists(atPath: target.destination.path) {
                    try manager.removeItem(at: target.destination)
                }
                try manager.moveItem(at: location, to: target.destination)
                outcome = .finished
            } catch {
                outcome = .failed(.network(error.localizedDescription))
            }
            return name
        }
        guard let name else { return }
        if retry { start(name) }
        if let outcome { send(outcome, name, downloadTask) }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        guard let error = error as NSError? else { return }
        var retry = false
        let name: String? = lock.withLock {
            guard let name = name(of: task) else { return nil }
            live[name] = nil
            let wasResumed = resumed.remove(task.taskIdentifier) != nil
            let cancelled = error.domain == NSURLErrorDomain && error.code == NSURLErrorCancelled
            if let data = error.userInfo[NSURLSessionDownloadTaskResumeData] as? Data,
                let resume = target(name)?.resume, !wasResumed || cancelled
            {
                try? FileManager.default.createDirectory(
                    at: resume.deletingLastPathComponent(),
                    withIntermediateDirectories: true)
                try? data.write(to: resume, options: .atomic)
            }
            retry = wasResumed && !cancelled
            return name
        }
        guard let name else { return }
        if retry {
            // The signed CDN link inside the resume data may have expired.
            start(name)
        } else if error.code == NSURLErrorCancelled {
            send(.interrupted, name, task)
        } else {
            send(.failed(.network(error.localizedDescription)), name, task)
        }
    }

    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        finishedEvents()
    }
}
