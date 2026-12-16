import Foundation

/// Serves canned responses by URL path suffix.
final class StubURLProtocol: URLProtocol, @unchecked Sendable {
    struct Reply {
        var status = 200
        var body = Data()
        var delay: TimeInterval = 0
        /// Drops the connection after this many body bytes.
        var breakAfter: Int?
    }

    /// One server per test: replies are keyed by repository, which every test picks uniquely.
    private static let lock = NSLock()
    nonisolated(unsafe) private static var replies: [String: Reply] = [:]
    nonisolated(unsafe) private static var log: [String] = []

    static func serve(_ reply: Reply, at key: String) {
        lock.withLock { replies[key] = reply }
    }

    /// Paths requested from `repository`, as `<file path>`.
    static func requests(_ repository: String) -> [String] {
        lock.withLock {
            log.filter { $0.hasPrefix(repository + "/") }.map { String($0.dropFirst(repository.count + 1)) }
        }
    }

    private var stopped = false

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        // /<owner>/<repo>/resolve/<revision>/<path>
        let parts = request.url!.path.split(separator: "/").map(String.init)
        let key = parts[0] + "/" + parts[1] + "/" + parts.dropFirst(4).joined(separator: "/")
        let reply = Self.lock.withLock {
            Self.log.append(key)
            return Self.replies[key] ?? Reply(status: 404, body: Data("not found".utf8))
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + reply.delay) { [self] in
            guard !Self.lock.withLock({ stopped }) else { return }
            let response = HTTPURLResponse(
                url: request.url!, statusCode: reply.status, httpVersion: "HTTP/1.1",
                headerFields: ["Content-Length": String(reply.body.count)])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            if let count = reply.breakAfter {
                client?.urlProtocol(self, didLoad: reply.body.prefix(count))
                client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost))
            } else {
                client?.urlProtocol(self, didLoad: reply.body)
                client?.urlProtocolDidFinishLoading(self)
            }
        }
    }

    override func stopLoading() { Self.lock.withLock { stopped = true } }
}
