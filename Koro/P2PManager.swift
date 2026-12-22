import Combine
import Foundation
import Network
import SwiftData
import Synchronization

#if os(iOS)
    import UIKit
#endif

// MARK: - Sync Logging

/// What a sync log line reports. The log view shows each kind as an SF Symbol.
nonisolated enum SyncLogKind: String, CaseIterable {
    case started, stopped, connected, listening, browsing, discovered, waiting, timeout, warning, error
    case rejected, replaced, duplicate, paired, metric, manifest, merge, summary, finished, completed
    case folder, entry, note, deleted, tombstone, skipped, position, sent, received, audioDropped

    var symbolName: String {
        switch self {
        case .started: "play.circle.fill"
        case .stopped: "stop.circle.fill"
        case .connected: "link.circle.fill"
        case .listening: "antenna.radiowaves.left.and.right"
        case .browsing: "magnifyingglass"
        case .discovered: "scope"
        case .waiting: "hourglass"
        case .timeout: "clock.badge.exclamationmark"
        case .warning: "exclamationmark.triangle.fill"
        case .error: "xmark.octagon.fill"
        case .rejected: "nosign"
        case .replaced: "arrow.triangle.2.circlepath"
        case .duplicate: "arrow.triangle.branch"
        case .paired: "person.2.fill"
        case .metric: "chart.bar.fill"
        case .manifest: "shippingbox.fill"
        case .merge: "arrow.triangle.merge"
        case .summary: "list.bullet.clipboard"
        case .finished: "flag.checkered"
        case .completed: "checkmark.circle.fill"
        case .folder: "folder.fill"
        case .entry: "doc.fill"
        case .note: "note.text"
        case .deleted: "trash.fill"
        case .tombstone: "archivebox.fill"
        case .skipped: "forward.end.fill"
        case .position: "bookmark.fill"
        case .sent: "arrow.up.circle.fill"
        case .received: "arrow.down.circle.fill"
        case .audioDropped: "speaker.slash.fill"
        }
    }
}

struct SyncLogEntry: Identifiable {
    let id = UUID()
    let timestamp: String
    let kind: SyncLogKind
    let message: String

    /// Plain-text form for the console and the clipboard.
    var line: String { "[\(timestamp)] [\(kind.rawValue)] \(message)" }
}

@MainActor
final class SyncLogger: ObservableObject {
    static let shared = SyncLogger()
    @Published var logs: [SyncLogEntry] = []

    var text: String { logs.map(\.line).joined(separator: "\n") }

    func log(_ kind: SyncLogKind, _ message: String) {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss.SSS"
        let entry = SyncLogEntry(timestamp: formatter.string(from: Date()), kind: kind, message: message)
        print(entry.line)
        logs.append(entry)
    }

    func clear() {
        logs.removeAll()
    }
}

nonisolated func syncLog(_ kind: SyncLogKind, _ message: String) {
    Task { @MainActor in
        SyncLogger.shared.log(kind, message)
    }
}

// MARK: - Peer state

enum PeerSyncState: Equatable {
    case idle
    case connecting
    case exchangingManifest
    case transferring(completed: Int, total: Int)
    case synced
    case failed(String)
}

struct PeerInfo: Identifiable {
    let id: UUID  // remote peerUUID
    var displayName: String
    var state: PeerSyncState
}

enum EstimatedTransport: Equatable {
    case idle
    case measuring
    case wifi(speed: Double)
    case bluetooth(speed: Double)

    var displayName: String {
        switch self {
        case .idle:
            return "Idle"
        case .measuring:
            return "Measuring…"
        case .wifi(let speed):
            let s = ByteCountFormatter.string(fromByteCount: Int64(speed), countStyle: .file) + "/s"
            return "Wi-Fi (\(s))"
        case .bluetooth(let speed):
            let s = ByteCountFormatter.string(fromByteCount: Int64(speed), countStyle: .file) + "/s"
            return "Bluetooth (\(s))"
        }
    }

    /// SF Symbol shown next to `displayName`; none until a transfer has been measured.
    var symbolName: String? {
        switch self {
        case .idle, .measuring: nil
        case .wifi: "bolt.fill"
        case .bluetooth: "tortoise.fill"
        }
    }

    var isBluetooth: Bool {
        if case .bluetooth = self { return true }
        return false
    }
}

// MARK: - Wire payload

nonisolated struct HelloPayload: Codable {
    let peerUUID: UUID
    let displayName: String
    let manifest: SyncManifest
    /// Whether the peer understands `unavailable:` resources. Absent from older peers, which ignore the key.
    var supportsUnavailable: Bool? = nil
    // The formats this peer speaks (`FormatVersions`). Peers proceed only when all of them match ours; a missing
    // key never matches. A peer refused for a mismatch gets a hello without a manifest, so it can say why.
    var protocolVersion: Int? = nil
    var documentSchemaVersion: Int? = nil
    var projectionVersion: Int? = nil

    /// The first format of this hello that differs from ours, or nil.
    var versionMismatch: FormatVersions.Mismatch? {
        FormatVersions.syncMismatch(
            protocol: protocolVersion, documentSchema: documentSchemaVersion, projection: projectionVersion)
    }
}

// MARK: - P2PManager

/// Manages local-network discovery, connection, and sync lifecycle using Apple Network.framework (TN3213).
@MainActor
final class P2PManager: NSObject, ObservableObject {

    static let shared = P2PManager()

    // MARK: Published state

    @Published var peers: [PeerInfo] = []
    /// Why each peer was refused (a format of another version), by peer, until that peer connects or sync is
    /// restarted. Shown on the sync screen.
    @Published var refusals: [String: String] = [:]
    @Published var isSyncing = false
    @Published var estimatedTransport: EstimatedTransport = .idle
    @Published var lastTransferSpeed: Double? = nil
    @Published var activeTransfersCount: Int = 0

    // MARK: Private

    /// Primary type plus `_http._tcp` fallback: hosts like LiveContainer only allow Bonjour types from
    /// their own Info.plist allowlist, which includes `_http._tcp` but not ours. Discovery on `_http._tcp`
    /// is therefore strictly filtered by the TXT marker below.
    private let serviceTypes = ["_koro-sync._tcp", "_http._tcp"]
    private static let txtMarkerKey = "koro"
    private static let txtMarkerValue = "1"
    private var listeners: [NWListener] = []
    private var browsers: [NWBrowser] = []
    private let networkQueue = DispatchQueue(label: "com.koro.p2p.network", qos: .userInitiated)

    var activeConnections: [UUID: PeerConnection] = [:]
    var pendingConnections: [PeerConnection] = []
    /// Peers we currently have an outbound attempt (connecting or awaiting Hello) for.
    var pendingOutboundPeerIDs: Set<UUID> = []
    /// Peers that speak another version of a format, until sync is restarted.
    var refusedPeerIDs: Set<UUID> = []
    /// Attempts in a row that a peer ended without answering our hello. At the limit it is not dialed again until it
    /// leaves the network and comes back, or sync is restarted.
    private(set) var unansweredAttempts: [UUID: Int] = [:]
    static let unansweredLimit = 3
    /// Candidate endpoints per service type, keyed by peer id. One peer may appear under several types.
    private var discovered: [String: [UUID: (name: String, endpoint: NWEndpoint)]] = [:]
    /// Endpoints that already failed for a peer; the next attempt falls through to another service type.
    var failedEndpoints: [UUID: Set<NWEndpoint>] = [:]
    private(set) var modelContext: ModelContext?
    private var resourceStartTimes: [String: Date] = [:]
    private var sessionBytesTransferred: Int64 = 0
    private var sessionTransferStartTime: Date?

    // MARK: Identity

    static var deviceName: String {
        #if os(macOS)
            Host.current().localizedName ?? ProcessInfo.processInfo.hostName
        #else
            UIDevice.current.name
        #endif
    }

    #if os(macOS)
        static let ownPeerUUID = MacPeerIdentity.load()
    #else
        static var ownPeerUUID: UUID {
            let defaults = UserDefaults.standard
            let vendorKey = "koro.vendorID"
            let peerKey = "koro.peerUUID"
            let currentVendorID = UIDevice.current.identifierForVendor?.uuidString ?? ""

            if let stored = defaults.string(forKey: peerKey),
                let uuid = UUID(uuidString: stored),
                defaults.string(forKey: vendorKey) == currentVendorID
            {
                return uuid
            }
            let fresh = UUID()
            defaults.set(fresh.uuidString, forKey: peerKey)
            defaults.set(currentVendorID, forKey: vendorKey)
            return fresh
        }
    #endif

    static var hasEverPaired: Bool {
        get { UserDefaults.standard.bool(forKey: "koro.hasEverPaired") }
        set { UserDefaults.standard.set(newValue, forKey: "koro.hasEverPaired") }
    }

    private override init() { super.init() }

    // MARK: - Lifecycle

    func start(modelContext: ModelContext) {
        self.modelContext = modelContext
        estimatedTransport = .idle
        lastTransferSpeed = nil
        activeTransfersCount = 0
        resourceStartTimes.removeAll()
        activeConnections.removeAll()
        pendingConnections.removeAll()
        pendingOutboundPeerIDs.removeAll()
        refusedPeerIDs.removeAll()
        unansweredAttempts.removeAll()
        refusals.removeAll()
        discovered.removeAll()
        failedEndpoints.removeAll()
        peers.removeAll()

        syncLog(.started, "P2P started — own ID: \(P2PManager.ownPeerUUID) [Network.framework]")
        for type in serviceTypes {
            startListener(type: type)
            startBrowser(type: type)
        }
    }

    /// Stops sync for good, as for erasing the library: disconnects every peer, forgets the store it was started
    /// with and drops what was staged for it.
    func shutDown() {
        stop()
        modelContext = nil
        SyncEngine.discardAll()
    }

    func stop() {
        listeners.forEach { $0.cancel() }
        listeners.removeAll()
        browsers.forEach { $0.cancel() }
        browsers.removeAll()

        for conn in activeConnections.values {
            conn.cancel()
        }
        activeConnections.removeAll()
        for conn in pendingConnections {
            conn.cancel()
        }
        pendingConnections.removeAll()
        pendingOutboundPeerIDs.removeAll()
        refusedPeerIDs.removeAll()
        unansweredAttempts.removeAll()
        refusals.removeAll()
        discovered.removeAll()
        failedEndpoints.removeAll()
        peers.removeAll()
        resourceStartTimes.removeAll()
        activeTransfersCount = 0
        syncLog(.stopped, "P2P stopped")
    }

    // MARK: - Listener & Browser

    private func createNetworkParameters() -> NWParameters {
        let tcpOptions = NWProtocolTCP.Options()
        tcpOptions.enableKeepalive = true
        tcpOptions.keepaliveIdle = 2
        tcpOptions.noDelay = true
        // Fail a SYN sent into the void (peer left Wi-Fi, stale Bonjour record) in seconds instead of ~75 s,
        // so the .waiting/.failed handling and endpoint fallback kick in quickly.
        tcpOptions.connectionTimeout = 10

        let params = NWParameters(tls: nil, tcp: tcpOptions)
        params.prohibitedInterfaceTypes = [.cellular]
        return params
    }

    private func createBrowserParameters() -> NWParameters {
        let params = NWParameters()
        params.prohibitedInterfaceTypes = [.cellular]
        return params
    }

    private func startListener(type serviceType: String) {
        do {
            let params = createNetworkParameters()
            let l = try NWListener(using: params)
            var txt = NWTXTRecord()
            txt[P2PManager.txtMarkerKey] = P2PManager.txtMarkerValue
            txt["id"] = P2PManager.ownPeerUUID.uuidString
            l.service = NWListener.Service(name: P2PManager.deviceName, type: serviceType, txtRecord: txt)

            l.stateUpdateHandler = { state in
                Task { @MainActor in
                    switch state {
                    case .ready:
                        syncLog(
                            .listening, "NWListener ready and advertising \(P2PManager.deviceName) [\(serviceType)]")
                    case .waiting(let error):
                        syncLog(.waiting, "NWListener waiting [\(serviceType)]: \(error)")
                    case .failed(let error):
                        syncLog(.warning, "NWListener failed [\(serviceType)]: \(error)")
                    default:
                        break
                    }
                }
            }

            l.newConnectionHandler = { [weak self] inboundConn in
                Task { @MainActor [weak self] in
                    self?.handleInboundConnection(inboundConn)
                }
            }

            l.start(queue: networkQueue)
            self.listeners.append(l)
        } catch {
            syncLog(.error, "Failed to create NWListener: \(error)")
        }
    }

    private func startBrowser(type serviceType: String) {
        let params = createBrowserParameters()
        let b = NWBrowser(for: .bonjourWithTXTRecord(type: serviceType, domain: nil), using: params)

        b.stateUpdateHandler = { state in
            Task { @MainActor in
                switch state {
                case .ready:
                    syncLog(.browsing, "NWBrowser searching for peers on Wi-Fi… [\(serviceType)]")
                case .waiting(let error):
                    syncLog(.waiting, "NWBrowser waiting [\(serviceType)]: \(error)")
                case .failed(let error):
                    syncLog(.warning, "NWBrowser failed [\(serviceType)]: \(error)")
                default:
                    break
                }
            }
        }

        b.browseResultsChangedHandler = { [weak self] results, changes in
            Task { @MainActor [weak self] in
                syncLog(.browsing, "NWBrowser update [\(serviceType)]: \(results.count) result(s)")
                self?.handleDiscoveredEndpoints(results, type: serviceType)
            }
        }

        b.start(queue: networkQueue)
        self.browsers.append(b)
    }

    private func handleDiscoveredEndpoints(_ results: Set<NWBrowser.Result>, type: String) {
        let ownID = P2PManager.ownPeerUUID
        var found: [UUID: (name: String, endpoint: NWEndpoint)] = [:]

        for result in results {
            guard case .service(let name, _, _, _) = result.endpoint else { continue }

            // Strict filter: only services carrying our TXT marker and a valid peer id.
            // Mandatory because `_http._tcp` is shared with printers, routers, NAS, etc.
            guard case .bonjour(let txt) = result.metadata,
                txt[P2PManager.txtMarkerKey] == P2PManager.txtMarkerValue,
                let idStr = txt["id"], let remoteID = UUID(uuidString: idStr)
            else { continue }

            if remoteID == ownID { continue }

            // Deterministic initiator: device with the greater peer UUID initiates connection
            if ownID.uuidString < remoteID.uuidString {
                syncLog(.waiting, "Discovered \(name) [\(type)] — waiting for remote to connect (their ID is greater)")
                continue
            }
            found[remoteID] = (name, result.endpoint)
        }
        discovered[type] = found

        // A fresh browse update gives previously failed endpoints another chance (unless an attempt is running).
        failedEndpoints = failedEndpoints.filter { pendingOutboundPeerIDs.contains($0.key) }

        let present = Set(discovered.values.flatMap { $0.keys })
        forgetUnansweredPeers(notIn: present)
        for id in present {
            connectIfNeeded(peerID: id)
        }
    }

    /// Starts one outbound attempt for the peer, using the first service type whose endpoint hasn't failed yet.
    private func connectIfNeeded(peerID: UUID) {
        guard activeConnections[peerID] == nil, !pendingOutboundPeerIDs.contains(peerID),
            !refusedPeerIDs.contains(peerID), unansweredAttempts[peerID, default: 0] < Self.unansweredLimit
        else { return }
        let failed = failedEndpoints[peerID] ?? []
        for type in serviceTypes {
            guard let candidate = discovered[type]?[peerID], !failed.contains(candidate.endpoint) else { continue }
            syncLog(.discovered, "Discovered peer: \(candidate.name) [\(type)] — connecting…")
            pendingOutboundPeerIDs.insert(peerID)
            connect(to: candidate.endpoint, displayName: candidate.name, expectedPeerID: peerID)
            return
        }
    }

    /// An outbound connection ended; see `PeerConnection.EndOutcome`.
    func connectionEnded(
        _ outcome: PeerConnection.EndOutcome, peerName: String, peerID: UUID?, endpoint: NWEndpoint?
    ) {
        switch outcome {
        case .none:
            break
        case .retryOtherEndpoint:
            if let peerID, let endpoint { outboundAttemptFailed(peerID: peerID, endpoint: endpoint) }
        case .unanswered:
            helloUnanswered(by: peerName, peerID: peerID)
        }
    }

    /// The peer did not answer our hello: a dropped connection, a suspended app, or an older build that ignores ours.
    /// Tried again a few times, then given up. The message claims no version: it is not known.
    func helloUnanswered(by name: String, peerID: UUID?) {
        if let peerID {
            let attempts = unansweredAttempts[peerID, default: 0] + 1
            unansweredAttempts[peerID] = attempts
            if attempts < Self.unansweredLimit {
                syncLog(.waiting, "\(name) ended the connection before answering our hello — trying again")
                Task { [weak self] in
                    try? await Task.sleep(for: .seconds(3 * attempts))
                    self?.connectIfNeeded(peerID: peerID)
                }
                return
            }
        }
        syncLog(.rejected, "\(name) did not answer our hello — not dialing it again")
        refusals[peerID?.uuidString ?? name] =
            "\(name) did not answer. It may run a different version of Koro; update the app on both devices."
    }

    /// A peer that left the network starts anew when it comes back. A refusal over a format version stays.
    func forgetUnansweredPeers(notIn present: Set<UUID>) {
        for id in unansweredAttempts.keys where !present.contains(id) {
            unansweredAttempts[id] = nil
            if !refusedPeerIDs.contains(id) { refusals[id.uuidString] = nil }
        }
    }

    /// Called when an outbound attempt ended before a valid Hello; falls back to the peer's other service type.
    func outboundAttemptFailed(peerID: UUID, endpoint: NWEndpoint) {
        failedEndpoints[peerID, default: []].insert(endpoint)
        connectIfNeeded(peerID: peerID)
    }

    private func connect(to endpoint: NWEndpoint, displayName: String, expectedPeerID: UUID) {
        let params = createNetworkParameters()
        let conn = NWConnection(to: endpoint, using: params)
        let peerConn = PeerConnection(
            connection: conn, displayName: displayName, endpoint: endpoint, isOutbound: true, manager: self,
            expectedPeerID: expectedPeerID)
        pendingConnections.append(peerConn)
        peerConn.start()
    }

    /// Checks done before a listener answers with its own Hello (no manifest for self/duplicate connections).
    func shouldAccept(hello: HelloPayload, connection: PeerConnection) -> Bool {
        if hello.peerUUID == P2PManager.ownPeerUUID { return false }
        if let existing = activeConnections[hello.peerUUID], existing !== connection {
            // Only the device with the greater UUID initiates, so a fresh inbound connection means the peer
            // already dropped the old one (e.g. app restart) — replace it. Outbound duplicates are dropped.
            guard !connection.isOutbound else { return false }
            syncLog(.replaced, "Replacing stale connection with \(hello.displayName)")
            activeConnections.removeValue(forKey: hello.peerUUID)
            existing.cancel()
        }
        return true
    }

    private func handleInboundConnection(_ conn: NWConnection) {
        let peerConn = PeerConnection(connection: conn, displayName: "Remote Device", isOutbound: false, manager: self)
        pendingConnections.append(peerConn)
        peerConn.start()
    }

    // MARK: - Handshake & Tie-breaking

    /// A peer speaks another version of a format: nothing is exchanged, and the message says which format.
    func refuse(peer name: String, peerID: UUID?, mismatch: FormatVersions.Mismatch) {
        // Not dialed again until sync is restarted: another attempt meets the same refusal.
        if let peerID { refusedPeerIDs.insert(peerID) }
        refusals[peerID?.uuidString ?? name] =
            "\(name) was not synced. \(mismatch.localizedDescription) Update Koro on both devices."
    }

    func handlePeerHello(hello: HelloPayload, connection: PeerConnection) {
        pendingConnections.removeAll { $0 === connection }
        refusals[hello.peerUUID.uuidString] = nil
        unansweredAttempts[hello.peerUUID] = nil
        let remoteUUID = hello.peerUUID
        if remoteUUID == P2PManager.ownPeerUUID {
            connection.cancel()
            return
        }
        let remoteName = hello.displayName
        connection.displayName = remoteName

        if let existing = activeConnections[remoteUUID], existing !== connection {
            syncLog(
                .duplicate, "Active connection with \(remoteName) already established — dropping duplicate connection")
            connection.cancel()
            return
        }

        activeConnections[remoteUUID] = connection

        if let idx = peers.firstIndex(where: { $0.id == remoteUUID }) {
            peers[idx].displayName = remoteName
            peers[idx].state = .exchangingManifest
        } else {
            peers.append(PeerInfo(id: remoteUUID, displayName: remoteName, state: .exchangingManifest))
        }

        if !P2PManager.hasEverPaired {
            P2PManager.hasEverPaired = true
            syncLog(.paired, "First pairing — tombstones enabled")
        }

        guard let context = modelContext else { return }
        // Starts when this peer's hello has arrived, not when the sync began, and all peers share the one interval:
        // the first to reach `.synced` or `.failed` closes it.
        BooksPerf.open("sync.afterHello")
        BooksPerf.measure("sync.merge", detail: "\(hello.manifest.entries.count) entries in the peer's manifest") {
            SyncEngine.merge(
                remote: hello.manifest,
                remotePeerUUID: remoteUUID,
                context: context,
                manager: self
            )
        }
    }

    // MARK: - Send Resource

    func sendResource(
        at fileURL: URL, withName resourceName: String, to peerUUID: UUID,
        completion: @escaping @MainActor (Error?) -> Void
    ) {
        guard let connection = activeConnections[peerUUID] else {
            completion(
                NSError(
                    domain: "P2PManager", code: -1,
                    userInfo: [NSLocalizedDescriptionKey: "No active connection to peer"]))
            return
        }
        connection.sendResource(at: fileURL, name: resourceName, completion: completion)
    }

    func sendResource(
        data: Data, withName resourceName: String, to peerUUID: UUID,
        completion: @escaping @MainActor (Error?) -> Void
    ) {
        guard let connection = activeConnections[peerUUID] else {
            completion(
                NSError(
                    domain: "P2PManager", code: -1,
                    userInfo: [NSLocalizedDescriptionKey: "No active connection to peer"]))
            return
        }
        connection.sendResource(data: data, name: resourceName, completion: completion)
    }

    func peerSupportsUnavailable(_ peerUUID: UUID) -> Bool {
        activeConnections[peerUUID]?.supportsUnavailable == true
    }

    // MARK: - Internal state updaters

    func setPeerState(_ uuid: UUID, _ state: PeerSyncState) {
        if let idx = peers.firstIndex(where: { $0.id == uuid }) {
            peers[idx].state = state
        }
        switch state {
        case .synced: BooksPerf.close("sync.afterHello", "synced")
        case .failed(let message): BooksPerf.close("sync.afterHello", "failed: \(message)")
        default: break
        }
    }

    func recordTransferStart(name: String) {
        if sessionTransferStartTime == nil {
            sessionTransferStartTime = Date()
            sessionBytesTransferred = 0
        }
        resourceStartTimes[name] = Date()
        activeTransfersCount += 1
        if estimatedTransport == .idle {
            estimatedTransport = .measuring
        }
    }

    func recordTransferMetric(bytes: Int64, duration: TimeInterval, name: String) {
        activeTransfersCount = max(0, activeTransfersCount - 1)
        sessionBytesTransferred += bytes

        if sessionTransferStartTime == nil {
            sessionTransferStartTime = Date().addingTimeInterval(-duration)
        }
        let sessionElapsed = sessionTransferStartTime.map { Date().timeIntervalSince($0) } ?? duration
        let speed =
            sessionElapsed > 0.05
            ? Double(sessionBytesTransferred) / sessionElapsed : Double(bytes) / max(0.001, duration)

        lastTransferSpeed = speed
        estimatedTransport = .wifi(speed: speed)

        if activeTransfersCount == 0 {
            sessionTransferStartTime = nil
            sessionBytesTransferred = 0
        }

        let speedStr = ByteCountFormatter.string(fromByteCount: Int64(speed), countStyle: .file) + "/s"
        let sizeStr = ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
        syncLog(
            .metric,
            "Transfer metric: \(name) (\(sizeStr) in \(String(format: "%.1f", duration))s @ \(speedStr)) → \(estimatedTransport.displayName)"
        )
    }
}

// MARK: - PeerConnection

nonisolated final class PeerConnection: @unchecked Sendable {
    let connection: NWConnection
    private let name: Mutex<String>
    var displayName: String {
        get { name.withLock { $0 } }
        set { name.withLock { $0 = newValue } }
    }
    let endpoint: NWEndpoint?
    let isOutbound: Bool
    weak var manager: P2PManager?
    var peerUUID: UUID?
    let expectedPeerID: UUID?
    private let finishLock = NSLock()
    private var finished = false
    private var _receivedHello = false
    private var connectTimer: DispatchWorkItem?

    /// Written on the connection queue, read from any thread — guarded by `finishLock`.
    private var receivedHello: Bool {
        get {
            finishLock.lock()
            defer { finishLock.unlock() }
            return _receivedHello
        }
        set {
            finishLock.lock()
            _receivedHello = newValue
            finishLock.unlock()
        }
    }

    private var _refused = false
    /// The peer speaks another version of a format. Set before the connection is closed, so that closing it never
    /// counts as a failed attempt to retry elsewhere.
    private var isRefused: Bool {
        finishLock.lock()
        defer { finishLock.unlock() }
        return _refused
    }

    private var _helloSent = false
    /// Our hello reached the network. An outbound connection speaks first, so this is what separates a peer that
    /// closed on us after reading it from a connection that never got going.
    private var helloSent: Bool {
        finishLock.lock()
        defer { finishLock.unlock() }
        return _helloSent
    }

    private func markHelloSent() {
        finishLock.lock()
        _helloSent = true
        finishLock.unlock()
    }

    /// What the end of a connection means for the peer it was dialed to.
    nonisolated enum EndOutcome: Equatable {
        /// Nothing to do: it was ours to close, a peer's own connection, or it ended after the hello.
        case none
        /// It never got going (no connection, no hello sent): try the peer's other address.
        case retryOtherEndpoint
        /// Our hello was sent and the peer closed or fell silent without answering: an older build drops frames
        /// of a version it does not know without a word. Another address would meet the same silence.
        case unanswered
    }

    nonisolated static func endOutcome(
        retry: Bool, isOutbound: Bool, helloReceived: Bool, refused: Bool, helloSent: Bool
    ) -> EndOutcome {
        guard retry, isOutbound, !helloReceived, !refused else { return .none }
        return helloSent ? .unanswered : .retryOtherEndpoint
    }

    private func markRefused() {
        finishLock.lock()
        _refused = true
        finishLock.unlock()
    }

    // Protocol limits — frames from non-Koro clients (e.g. HTTP on `_http._tcp`) are rejected early.
    private static let helloTimeout: TimeInterval = 10
    /// How long a connection may sit in `.waiting` (unreachable/stale endpoint) before we give up and try the next one.
    private static let connectTimeout: TimeInterval = 12
    private static let maxHelloSize: UInt64 = 16 * 1024 * 1024
    private static let maxHeaderSize: UInt32 = 4096
    // Wire format: "KORO" magic (4) | version (1) | type (1) | headerLen u32 BE (4) | dataLen u64 BE (8)
    static let frameMagic: [UInt8] = [0x4B, 0x4F, 0x52, 0x4F]
    static let protocolVersion = UInt8(FormatVersions.syncProtocol)
    static let frameHeaderSize = 18

    static func makeFrameHeader(type: UInt8, headerLen: UInt32, dataLen: UInt64) -> Data {
        var d = Data(frameMagic)
        d.append(protocolVersion)
        d.append(type)
        withUnsafeBytes(of: headerLen.bigEndian) { d.append(contentsOf: $0) }
        withUnsafeBytes(of: dataLen.bigEndian) { d.append(contentsOf: $0) }
        return d
    }

    private static let maxResourceSize: UInt64 = 1024 * 1024 * 1024

    private let queue = DispatchQueue(label: "com.koro.p2p.peerconnection", qos: .userInitiated)

    init(
        connection: NWConnection, displayName: String, endpoint: NWEndpoint? = nil, isOutbound: Bool,
        manager: P2PManager, expectedPeerID: UUID? = nil
    ) {
        self.expectedPeerID = expectedPeerID
        self.connection = connection
        self.name = Mutex(displayName)
        self.endpoint = endpoint
        self.isOutbound = isOutbound
        self.manager = manager
    }

    func start() {
        syncLog(.waiting, "Connecting to \(displayName)…")
        connection.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                syncLog(.connected, "Connected: \(self.displayName)")
                self.connectTimer?.cancel()
                self.connectTimer = nil
                // Start the Hello timer only now: while a Local Network prompt is open the connection
                // legitimately sits in .waiting for longer than the timeout.
                self.queue.asyncAfter(deadline: .now() + PeerConnection.helloTimeout) { [weak self] in
                    guard let self, !self.receivedHello else { return }
                    syncLog(.timeout, "No valid Hello from \(self.displayName) — dropping")
                    self.cancel(retryOtherEndpoint: true)
                }
                Task { @MainActor in
                    self.handleConnected()
                }
            case .waiting(let error):
                syncLog(.waiting, "Connection waiting with \(self.displayName): \(error)")
                self.armConnectTimerIfNeeded(for: error)
            case .failed(let error):
                syncLog(.warning, "Connection error with \(self.displayName): \(error)")
                self.handleDisconnect()
            case .cancelled:
                self.handleDisconnect()
            default:
                break
            }
        }
        connection.start(queue: queue)
    }

    /// NWConnection often stays in `.waiting` (ECONNREFUSED/ETIMEDOUT) instead of failing, e.g. for a stale Bonjour
    /// record. Without a timeout such an attempt would block the peer forever and the fallback endpoint would
    /// never be tried. PolicyDenied (-65570) is the exception: it means the Local Network prompt is still open
    /// (or permission is missing), so we keep waiting.
    private func armConnectTimerIfNeeded(for error: NWError) {
        if case .dns(let code) = error, code == -65570 { return }
        queue.async { [weak self] in
            guard let self, self.connectTimer == nil else { return }
            let item = DispatchWorkItem { [weak self] in
                guard let self, self.connection.state != .ready else { return }
                syncLog(.timeout, "Connection to \(self.displayName) still not ready — trying next endpoint")
                self.cancel(retryOtherEndpoint: true)
            }
            self.connectTimer = item
            self.queue.asyncAfter(deadline: .now() + PeerConnection.connectTimeout, execute: item)
        }
    }

    /// Explicitly closes the connection. Pass `retryOtherEndpoint` to let the manager fall back to
    /// the peer's other service type (only meaningful for outbound attempts that never got a Hello).
    func cancel(retryOtherEndpoint: Bool = false) {
        connection.cancel()
        cleanup(retry: retryOtherEndpoint)
    }

    private func handleDisconnect() {
        cleanup(retry: true)
    }

    /// Single teardown path (idempotent): drops pending/active bookkeeping once.
    private func cleanup(retry: Bool) {
        finishLock.lock()
        let alreadyFinished = finished
        finished = true
        finishLock.unlock()
        if alreadyFinished { return }

        // connectTimer is owned by `queue`; cancel it there to avoid racing the writer.
        // Held strongly: queued senders must hear back even if this is the last reference.
        queue.async { [self] in
            connectTimer?.cancel()
            connectTimer = nil
            failQueuedFrames()
        }
        let outcome = Self.endOutcome(
            retry: retry, isOutbound: isOutbound, helloReceived: receivedHello, refused: isRefused,
            helloSent: helloSent)
        Task { @MainActor in
            guard let manager = self.manager else { return }
            manager.pendingConnections.removeAll { $0 === self }
            if let id = self.expectedPeerID { manager.pendingOutboundPeerIDs.remove(id) }
            if let uuid = self.peerUUID, manager.activeConnections[uuid] === self {
                manager.activeConnections.removeValue(forKey: uuid)
                manager.peers.removeAll { $0.id == uuid }
                // A book that was still arriving is dropped: nothing of it was applied.
                SyncEngine.peerDisconnected(uuid)
                syncLog(.stopped, "Disconnected: \(self.displayName)")
            }
            manager.connectionEnded(
                outcome, peerName: self.displayName, peerID: self.expectedPeerID, endpoint: self.endpoint)
        }
    }

    @MainActor
    private func handleConnected() {
        // Only the initiator speaks first; the listener answers after a valid Hello arrives.
        if isOutbound {
            guard let manager = self.manager, let context = manager.modelContext,
                let manifest = SyncManifest.build(from: context)
            else { return }
            sendHello(manifest: manifest)
        }
        startReceiving()
    }

    // MARK: - Framing & Sending

    /// A frame waiting for its turn on the wire. Frames leave strictly one after another: a resource is
    /// streamed in chunks, and the next frame's bytes must not land in the middle of its payload.
    private nonisolated enum OutgoingFrame: Sendable {
        case message(Data, completion: @Sendable (Error?) -> Void)
        case file(URL, name: String, completion: @Sendable (Error?) -> Void)

        var completion: @Sendable (Error?) -> Void {
            switch self {
            case .message(_, let completion), .file(_, _, let completion): completion
            }
        }
    }

    /// The resource being streamed. Confined to `queue`, like the rest of the send state.
    private nonisolated final class OutgoingFile: @unchecked Sendable {
        let handle: FileHandle
        let name: String
        let size: UInt64
        let context: NWConnection.ContentContext
        let start = Date()
        let completion: @Sendable (Error?) -> Void
        var unread: UInt64
        var inFlight = 0
        var isDone = false

        init(handle: FileHandle, name: String, size: UInt64, completion: @escaping @Sendable (Error?) -> Void) {
            self.handle = handle
            self.name = name
            self.size = size
            self.unread = size
            self.context = NWConnection.ContentContext(identifier: name)
            self.completion = completion
        }
    }

    /// Bounds memory per connection to `sendWindow × sendChunkSize` however large the file is.
    private static let sendChunkSize = 256 * 1024
    private static let sendWindow = 4

    private var outgoing: [OutgoingFrame] = []  // queue-confined
    private var isStreamingFile = false  // queue-confined

    private var isFinished: Bool { finishLock.withLock { finished } }

    /// Set from the peer's Hello, which arrives before any resource is sent. Internal for tests.
    let peerSupportsUnavailable = Mutex(false)

    var supportsUnavailable: Bool { peerSupportsUnavailable.withLock { $0 } }

    /// A resource the peer was promised cannot be sent. Tell a peer that understands it, so it stops waiting.
    /// An older peer keeps waiting for that one resource, as it always did; closing the connection would cut
    /// off everything queued after it, on every sync. Only a frame an older peer would itself have rejected
    /// by dropping the connection (`closesOlderPeer`) still closes it.
    private func cannotSend(_ name: String, reason: String, closesOlderPeer: Bool = false) {
        if supportsUnavailable {
            syncLog(.error, "\(name): \(reason) — telling the peer it is unavailable")
            enqueue(.message(Self.unavailableFrame(for: name), completion: { _ in }))
        } else if closesOlderPeer {
            syncLog(.error, "\(name): \(reason) — closing the connection, as the peer would")
            cancel()
        } else {
            syncLog(.error, "\(name): \(reason) — the peer will keep waiting for it")
        }
    }

    static func resourceFrame(name: String, data: Data) -> Data {
        let nameData = Data(name.utf8)
        var frame = makeFrameHeader(type: 0x02, headerLen: UInt32(nameData.count), dataLen: UInt64(data.count))
        frame.append(nameData)
        frame.append(data)
        return frame
    }

    /// Tells the peer that a resource it may be waiting for will not come, so it stops waiting.
    /// Peers without this ignore it: an unknown resource type is discarded, not a protocol error.
    private static func unavailableFrame(for name: String) -> Data {
        resourceFrame(name: "unavailable:\(name)", data: Data())
    }

    private static func sendError(_ message: String) -> NSError {
        NSError(domain: "PeerConnection", code: -1, userInfo: [NSLocalizedDescriptionKey: message])
    }

    @MainActor
    func sendHello(manifest: SyncManifest) {
        let payload = HelloPayload(
            peerUUID: P2PManager.ownPeerUUID,
            displayName: P2PManager.deviceName,
            manifest: manifest,
            supportsUnavailable: true,
            protocolVersion: FormatVersions.syncProtocol,
            documentSchemaVersion: FormatVersions.documentSchema,
            projectionVersion: FormatVersions.projection
        )
        guard let data = try? JSONEncoder().encode(payload) else { return }
        BooksPerf.note("sync.hello sent: \(data.count) bytes, \(manifest.entries.count) entries")
        var frame = PeerConnection.makeFrameHeader(type: 0x01, headerLen: 0, dataLen: UInt64(data.count))
        frame.append(data)

        enqueue(
            .message(
                frame,
                completion: { [weak self] error in
                    if let error {
                        syncLog(.error, "Failed to send hello: \(error)")
                    } else {
                        self?.markHelloSent()
                    }
                }))
    }

    /// Small payloads (a body, tokens) are framed at once, so the caller needs no temp file.
    @MainActor
    func sendResource(data: Data, name: String, completion: @escaping @MainActor (Error?) -> Void) {
        let frame = Self.resourceFrame(name: name, data: data)
        let start = Date()
        enqueue(
            .message(
                frame,
                completion: { [weak self] error in
                    let duration = Date().timeIntervalSince(start)
                    Task { @MainActor in
                        if error == nil {
                            self?.manager?.recordTransferMetric(
                                bytes: Int64(data.count), duration: duration, name: name)
                        }
                        completion(error)
                    }
                }))
    }

    /// Streams the file from disk on the connection queue; the main actor only enqueues it.
    ///
    /// The frame may wait behind other transfers, and meanwhile sync or regeneration can replace the file
    /// (`replaceItemAt`). So it sends a snapshot taken now, matching the hashes and tokens the peer was told about.
    @MainActor
    func sendResource(at fileURL: URL, name: String, completion: @escaping @MainActor (Error?) -> Void) {
        let snapshot = FileManager.default.temporaryDirectory.appendingPathComponent("send-\(UUID().uuidString)")
        do {
            try FileSnapshot.make(of: fileURL, at: snapshot)
        } catch {
            cannotSend(name, reason: "cannot read it: \(error)")
            completion(error)
            return
        }
        enqueue(
            .file(
                snapshot, name: name,
                completion: { error in
                    try? FileManager.default.removeItem(at: snapshot)
                    Task { @MainActor in completion(error) }
                }))
    }

    private func enqueue(_ frame: OutgoingFrame) {
        queue.async { [self] in
            outgoing.append(frame)
            sendNextFrame()
        }
    }

    private func sendNextFrame() {
        dispatchPrecondition(condition: .onQueue(queue))
        while !isStreamingFile, !outgoing.isEmpty {
            if isFinished {
                failQueuedFrames()
                return
            }
            switch outgoing.removeFirst() {
            case .message(let data, let completion):
                // Sent whole, so the next frame can be handed over right away.
                connection.send(content: data, completion: .contentProcessed { completion($0) })
            case .file(let url, let name, let completion):
                startFile(at: url, name: name, completion: completion)
            }
        }
    }

    private func failQueuedFrames() {
        let pending = outgoing
        outgoing.removeAll()
        for frame in pending {
            frame.completion(Self.sendError("Connection closed"))
        }
    }

    private func startFile(at url: URL, name: String, completion: @escaping @Sendable (Error?) -> Void) {
        let handle: FileHandle
        let size: UInt64
        do {
            handle = try FileHandle(forReadingFrom: url)
            size = try handle.seekToEnd()
            try handle.seek(toOffset: 0)
        } catch {
            cannotSend(name, reason: "cannot open it: \(error)")
            completion(error)
            return
        }
        // The receiver would drop the connection on a frame this large.
        guard size <= PeerConnection.maxResourceSize else {
            try? handle.close()
            cannotSend(name, reason: "\(size) bytes, over the resource limit", closesOlderPeer: true)
            completion(Self.sendError("Resource too large: \(size) bytes"))
            return
        }

        let file = OutgoingFile(handle: handle, name: name, size: size, completion: completion)
        let nameData = Data(name.utf8)
        var header = PeerConnection.makeFrameHeader(type: 0x02, headerLen: UInt32(nameData.count), dataLen: size)
        header.append(nameData)

        isStreamingFile = true
        file.inFlight = 1
        // One context per frame: TCP will not start another context until this one is marked complete.
        connection.send(
            content: header, contentContext: file.context, isComplete: size == 0,
            completion: .contentProcessed { error in self.chunkProcessed(file, error: error) })
        sendChunks(of: file)
    }

    private func sendChunks(of file: OutgoingFile) {
        while !file.isDone, file.inFlight < Self.sendWindow, file.unread > 0 {
            let chunk: Data
            do {
                chunk = try file.handle.read(upToCount: Int(min(UInt64(Self.sendChunkSize), file.unread))) ?? Data()
            } catch {
                finish(file, error: error, breaksStream: true)
                return
            }
            // The header promised `size` bytes; a file that shrank leaves the stream unrecoverable.
            guard !chunk.isEmpty else {
                finish(file, error: Self.sendError("File shrank while sending"), breaksStream: true)
                return
            }
            file.unread -= UInt64(chunk.count)
            file.inFlight += 1
            connection.send(
                content: chunk, contentContext: file.context, isComplete: file.unread == 0,
                completion: .contentProcessed { error in self.chunkProcessed(file, error: error) })
        }
    }

    private func chunkProcessed(_ file: OutgoingFile, error: NWError?) {
        dispatchPrecondition(condition: .onQueue(queue))
        guard !file.isDone else { return }
        file.inFlight -= 1
        if let error {
            // The header promised the whole file; whatever follows would land inside its payload.
            finish(file, error: error, breaksStream: true)
        } else if file.unread == 0, file.inFlight == 0 {
            finish(file, error: nil, breaksStream: false)
        } else {
            sendChunks(of: file)
        }
    }

    private func finish(_ file: OutgoingFile, error: Error?, breaksStream: Bool) {
        file.isDone = true
        try? file.handle.close()
        if error == nil {
            let duration = Date().timeIntervalSince(file.start)
            let bytes = Int64(file.size)
            let name = file.name
            Task { @MainActor [weak self] in
                self?.manager?.recordTransferMetric(bytes: bytes, duration: duration, name: name)
            }
        }
        file.completion(error)
        isStreamingFile = false
        if breaksStream {
            cancel()
        }
        sendNextFrame()
    }

    // MARK: - Receiving

    func startReceiving() {
        receiveHeader()
    }

    private func receiveHeader() {
        let size = PeerConnection.frameHeaderSize
        connection.receive(minimumIncompleteLength: size, maximumLength: size) {
            [weak self] content, _, isComplete, error in
            guard let self else { return }
            if error != nil {
                self.handleDisconnect()
                return
            }
            guard let content, content.count == size else {
                if isComplete { self.handleDisconnect() }
                return
            }

            let bytes = [UInt8](content)
            guard Array(bytes[0..<4]) == PeerConnection.frameMagic else {
                syncLog(.rejected, "Not a Koro peer (bad magic) from \(self.displayName) — dropping")
                self.cancel()
                return
            }
            guard bytes[4] == PeerConnection.protocolVersion else {
                syncLog(
                    .rejected,
                    "Incompatible protocol version \(bytes[4]) (ours \(PeerConnection.protocolVersion)) from \(self.displayName) — dropping"
                )
                let mismatch = FormatVersions.Mismatch(
                    format: "sync protocol", ours: FormatVersions.syncProtocol, theirs: Int(bytes[4]))
                let name = self.displayName
                let peerID = self.expectedPeerID
                self.markRefused()
                Task { @MainActor in self.manager?.refuse(peer: name, peerID: peerID, mismatch: mismatch) }
                self.cancel()
                return
            }

            let type = bytes[5]
            let headerLen = bytes[6..<10].reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
            let dataLen = bytes[10..<18].reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }

            // Validate before converting to Int (UInt64 -> Int traps above Int.max).
            let valid: Bool
            if !self.receivedHello {
                valid = type == 0x01 && headerLen == 0 && dataLen > 0 && dataLen <= PeerConnection.maxHelloSize
            } else {
                switch type {
                case 0x01: valid = headerLen == 0 && dataLen > 0 && dataLen <= PeerConnection.maxHelloSize
                case 0x02:
                    valid = headerLen <= PeerConnection.maxHeaderSize && dataLen <= PeerConnection.maxResourceSize
                default: valid = false
                }
            }
            guard valid else {
                syncLog(.rejected, "Invalid frame from \(self.displayName) (type \(type), \(dataLen) bytes) — dropping")
                self.cancel()
                return
            }

            self.receivePayload(type: type, headerLen: Int(headerLen), dataLen: Int(dataLen))
        }
    }

    private func receivePayload(type: UInt8, headerLen: Int, dataLen: Int) {
        if headerLen > 0 {
            readExact(count: headerLen, toFile: nil) { [weak self] headerData, error in
                guard let self, let headerData else {
                    self?.handleDisconnect()
                    return
                }
                self.receiveData(type: type, headerData: headerData, dataLen: dataLen)
            }
        } else {
            self.receiveData(type: type, headerData: Data(), dataLen: dataLen)
        }
    }

    private func receiveData(type: UInt8, headerData: Data, dataLen: Int) {
        if type == 0x01 {  // Hello
            readExact(count: dataLen, toFile: nil) { [weak self] bodyData, error in
                guard let self, let bodyData else {
                    self?.handleDisconnect()
                    return
                }
                guard let hello = try? JSONDecoder().decode(HelloPayload.self, from: bodyData) else {
                    syncLog(.rejected, "Malformed Hello from \(self.displayName) — dropping")
                    self.cancel()
                    return
                }
                BooksPerf.note("sync.hello received: \(bodyData.count) bytes, \(hello.manifest.entries.count) entries")
                if let expected = self.expectedPeerID, expected != hello.peerUUID {
                    syncLog(.rejected, "Hello id mismatch from \(self.displayName) — dropping")
                    self.cancel()
                    return
                }
                if let mismatch = hello.versionMismatch {
                    // Nothing is exchanged. A listener answers with a hello that carries no library, so the other
                    // side can name the format too; the dialer closes the connection when it has read it.
                    syncLog(.rejected, "Incompatible \(mismatch.format) from \(hello.displayName) — refusing")
                    self.markRefused()
                    Task { @MainActor in
                        if !self.isOutbound { self.sendHello(manifest: SyncManifest.empty) }
                        self.manager?.refuse(peer: hello.displayName, peerID: hello.peerUUID, mismatch: mismatch)
                        self.queue.asyncAfter(deadline: .now() + 1) { self.cancel() }
                    }
                    return
                }
                self.receivedHello = true
                self.peerSupportsUnavailable.withLock { $0 = hello.supportsUnavailable == true }
                Task { @MainActor in
                    self.peerUUID = hello.peerUUID
                    self.displayName = hello.displayName
                    // Listener side: reply with our Hello first so it precedes any sync traffic.
                    if !self.isOutbound {
                        guard self.manager?.shouldAccept(hello: hello, connection: self) == true else {
                            syncLog(.duplicate, "Rejecting \(hello.displayName) before replying (self)")
                            self.cancel()
                            return
                        }
                        if let context = self.manager?.modelContext,
                            let manifest = SyncManifest.build(from: context)
                        {
                            self.sendHello(manifest: manifest)
                        }
                    }
                    self.manager?.handlePeerHello(hello: hello, connection: self)
                }
                self.receiveHeader()
            }
        } else if type == 0x02 {  // Resource
            let resourceName = String(data: headerData, encoding: .utf8) ?? ""
            let tempURL = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).tmp")
            FileManager.default.createFile(atPath: tempURL.path, contents: nil)
            guard let fileHandle = try? FileHandle(forWritingTo: tempURL) else {
                self.handleDisconnect()
                return
            }
            let receiveStart = Date()
            Task { @MainActor in
                self.manager?.recordTransferStart(name: resourceName)
            }
            readExact(count: dataLen, toFile: fileHandle) { [weak self] _, error in
                guard let self else { return }
                try? fileHandle.close()
                if error == nil {
                    let duration = Date().timeIntervalSince(receiveStart)
                    Task { @MainActor in
                        self.manager?.recordTransferMetric(
                            bytes: Int64(dataLen), duration: duration, name: resourceName)
                        if let peerUUID = self.peerUUID, let context = self.manager?.modelContext {
                            SyncEngine.handleReceivedResource(
                                name: resourceName,
                                at: tempURL,
                                fromPeerUUID: peerUUID,
                                context: context,
                                manager: self.manager!
                            )
                        }
                    }
                } else {
                    try? FileManager.default.removeItem(at: tempURL)
                }
                self.receiveHeader()
            }
        } else {
            readExact(count: dataLen, toFile: nil) { [weak self] _, _ in
                self?.receiveHeader()
            }
        }
    }

    private func readExact(count: Int, toFile: FileHandle?, completion: @escaping @Sendable (Data?, Error?) -> Void) {
        guard count > 0 else {
            completion(Data(), nil)
            return
        }
        let buffer = Mutex(Data(capacity: toFile == nil ? min(count, 512 * 1024) : 0))

        @Sendable func nextChunk(remaining: Int) {
            let toRead = min(remaining, 64 * 1024)
            connection.receive(minimumIncompleteLength: 1, maximumLength: toRead) {
                [weak self] data, _, isComplete, error in
                guard self != nil else { return }
                if let error {
                    completion(nil, error)
                    return
                }
                guard let data, !data.isEmpty else {
                    if isComplete {
                        completion(
                            nil,
                            NSError(
                                domain: "PeerConnection", code: -1,
                                userInfo: [NSLocalizedDescriptionKey: "Stream closed unexpectedly"]))
                    }
                    return
                }

                if let toFile {
                    try? toFile.write(contentsOf: data)
                } else {
                    buffer.withLock { $0.append(data) }
                }

                let left = remaining - data.count
                if left <= 0 {
                    completion(toFile == nil ? buffer.withLock { $0 } : nil, nil)
                } else {
                    nextChunk(remaining: left)
                }
            }
        }
        nextChunk(remaining: count)
    }
}
