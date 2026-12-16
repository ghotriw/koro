import Foundation
import Network
import Synchronization
import Testing

@testable import Koro

/// Resources are streamed in chunks; frames queued together must still arrive whole, in order,
/// with the bytes each file had when it was queued.
@MainActor
@Test(.timeLimit(.minutes(1))) func resourcesSentTogetherArriveAsWholeFramesInOrder() async throws {
    let dir = URL.temporaryDirectory.appending(path: "send-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }

    // Larger than the send window (4 × 256 KiB) and not a multiple of the chunk size.
    let files: [(name: String, data: Data)] = [
        ("audio:first", Data((0..<(1_300_000)).map { UInt8(truncatingIfNeeded: $0 &* 31) })),
        ("tokens:é", Data()),
        ("body:in-memory", Data("Ünïcode body ✓".utf8)),
        ("audio:second", Data((0..<(600_001)).map { UInt8(truncatingIfNeeded: $0 &* 7 &+ 3) })),
    ]
    for (index, file) in files.enumerated() {
        try file.data.write(to: dir.appending(path: "\(index)"))
    }
    // A file that is gone by the time it is sent arrives as an empty `unavailable` resource.
    let expectedFrames = files + [("unavailable:audio:gone", Data())]
    let expectedBytes = expectedFrames.reduce(0) {
        $0 + PeerConnection.frameHeaderSize + $1.name.utf8.count + $1.data.count
    }

    let queue = DispatchQueue(label: "test.listener")
    let listener = try NWListener(using: .tcp, on: .any)
    defer { listener.cancel() }
    let (inboundConnections, inboundContinuation) = AsyncStream.makeStream(of: NWConnection.self)
    listener.newConnectionHandler = { inboundContinuation.yield($0) }
    let port: NWEndpoint.Port = try await withCheckedThrowingContinuation { continuation in
        listener.stateUpdateHandler = { state in
            switch state {
            case .ready: continuation.resume(returning: listener.port!)
            case .failed(let error): continuation.resume(throwing: error)
            default: break
            }
        }
        listener.start(queue: queue)
    }

    // In the app `activeConnections` keeps the peer alive; its callbacks hold it weakly.
    let peer = PeerConnection(
        connection: NWConnection(host: "127.0.0.1", port: port, using: .tcp),
        displayName: "test", isOutbound: false, manager: P2PManager.shared)
    defer { peer.cancel() }
    peer.peerSupportsUnavailable.withLock { $0 = true }  // as its Hello would say
    peer.start()
    // The body goes from memory, the rest stream from disk; all share one queue.
    for (index, file) in files.enumerated() {
        if file.name.hasPrefix("body:") {
            peer.sendResource(data: file.data, name: file.name) { _ in }
        } else {
            peer.sendResource(at: dir.appending(path: "\(index)"), name: file.name) { _ in }
        }
    }
    // Sync or regeneration replaces audio while it waits in the queue; the queued bytes must not change.
    let replacement = dir.appending(path: "replacement")
    try Data("regenerated".utf8).write(to: replacement)
    _ = try FileManager.default.replaceItemAt(dir.appending(path: "\(files.count - 1)"), withItemAt: replacement)
    peer.sendResource(at: dir.appending(path: "gone"), name: "audio:gone") { _ in }

    var iterator = inboundConnections.makeAsyncIterator()
    let inbound = try #require(await iterator.next())
    defer { inbound.cancel() }
    inbound.start(queue: queue)
    let received: Data = try await withCheckedThrowingContinuation { continuation in
        let buffer = Mutex(Data())
        @Sendable func read() {
            inbound.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { data, _, isComplete, error in
                if let error { return continuation.resume(throwing: error) }
                let received = buffer.withLock {
                    $0.append(data ?? Data())
                    return $0
                }
                if received.count >= expectedBytes || isComplete { return continuation.resume(returning: received) }
                read()
            }
        }
        read()
    }
    #expect(received.count == expectedBytes)
    var offset = 0
    for file in expectedFrames {
        let header = received.subdata(in: offset..<offset + PeerConnection.frameHeaderSize)
        #expect(Array(header.prefix(4)) == PeerConnection.frameMagic)
        #expect(header[4] == PeerConnection.protocolVersion)
        #expect(header[5] == 0x02)
        let headerLen = header[6..<10].reduce(0) { $0 << 8 | Int($1) }
        let dataLen = header[10..<18].reduce(0) { $0 << 8 | Int($1) }
        offset += PeerConnection.frameHeaderSize
        #expect(String(decoding: received.subdata(in: offset..<offset + headerLen), as: UTF8.self) == file.name)
        offset += headerLen
        #expect(dataLen == file.data.count)
        #expect(received.subdata(in: offset..<offset + dataLen) == file.data)
        offset += dataLen
    }
}

/// A peer without `unavailable` support keeps waiting for a resource that cannot be sent, as it always did;
/// the connection stays open so everything queued after it still arrives.
@MainActor
@Test(.timeLimit(.minutes(1))) func olderPeerStillGetsWhatFollowsAResourceThatCannotBeSent() async throws {
    let queue = DispatchQueue(label: "test.listener")
    let listener = try NWListener(using: .tcp, on: .any)
    defer { listener.cancel() }
    let (inboundConnections, inboundContinuation) = AsyncStream.makeStream(of: NWConnection.self)
    listener.newConnectionHandler = { inboundContinuation.yield($0) }
    let port: NWEndpoint.Port = try await withCheckedThrowingContinuation { continuation in
        listener.stateUpdateHandler = { state in
            switch state {
            case .ready: continuation.resume(returning: listener.port!)
            case .failed(let error): continuation.resume(throwing: error)
            default: break
            }
        }
        listener.start(queue: queue)
    }

    let peer = PeerConnection(
        connection: NWConnection(host: "127.0.0.1", port: port, using: .tcp),
        displayName: "test", isOutbound: false, manager: P2PManager.shared)
    defer { peer.cancel() }
    peer.start()
    var iterator = inboundConnections.makeAsyncIterator()
    let inbound = try #require(await iterator.next())
    defer { inbound.cancel() }
    inbound.start(queue: queue)

    peer.sendResource(at: URL.temporaryDirectory.appending(path: "gone-\(UUID().uuidString)"), name: "audio:gone") {
        _ in
    }
    let body = Data("still here".utf8)
    peer.sendResource(data: body, name: "body:next") { _ in }
    let expected = PeerConnection.resourceFrame(name: "body:next", data: body)

    let received: Data = try await withCheckedThrowingContinuation { continuation in
        let buffer = Mutex(Data())
        @Sendable func read() {
            inbound.receive(minimumIncompleteLength: 1, maximumLength: 1 << 16) { data, _, isComplete, error in
                let received = buffer.withLock {
                    $0.append(data ?? Data())
                    return $0
                }
                if received.count >= expected.count || isComplete || error != nil {
                    return continuation.resume(returning: received)
                }
                read()
            }
        }
        read()
    }
    #expect(received == expected)
}
