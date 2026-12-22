import Foundation
import Observation

#if os(iOS)
    import UIKit
#endif

/// The folder's bookmark, this device's identity and the log. All survive a relaunch.
@MainActor @Observable
final class ProbeModel {
    private(set) var lines: [String] = []
    private(set) var folder: URL?
    private(set) var isWorking = false
    /// Devices that repeated this device's current nonce: a two-way exchange through iCloud.
    private(set) var confirmedBy: [String] = []

    @ObservationIgnored private let defaults = UserDefaults.standard
    @ObservationIgnored private var presenter: FolderPresenter?
    @ObservationIgnored private var lastSummary = ""
    private static let logFile = URL.documentsDirectory.appending(path: "probe-log.txt")

    static var build: String {
        let info = Bundle.main.infoDictionary
        return "\(info?["CFBundleShortVersionString"] ?? "?") (\(info?["CFBundleVersion"] ?? "?"))"
    }

    private var deviceID: UUID {
        if let id = defaults.string(forKey: "deviceID").flatMap(UUID.init) { return id }
        let id = UUID()
        defaults.set(id.uuidString, forKey: "deviceID")
        return id
    }

    private var deviceName: String {
        #if os(macOS)
            Host.current().localizedName ?? "Mac"
        #else
            UIDevice.current.name
        #endif
    }

    private var marker: Marker? {
        get { defaults.data(forKey: "marker").flatMap { try? JSONDecoder().decode(Marker.self, from: $0) } }
        set { defaults.set(newValue.flatMap { try? JSONEncoder().encode($0) }, forKey: "marker") }
    }

    init() {
        lines = ((try? String(contentsOf: Self.logFile, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
        let launches = defaults.integer(forKey: "launches") + 1
        defaults.set(launches, forKey: "launches")
        log("—— Launch \(launches), build \(Self.build), device \(deviceID.uuidString.prefix(8)) ——")
        log("bundle \(Bundle.main.bundleIdentifier ?? "nil"), \(ProcessInfo.processInfo.operatingSystemVersionString)")
        #if os(iOS)
            log("identifierForVendor \(UIDevice.current.identifierForVendor?.uuidString.prefix(8) ?? "nil")")
        #endif
        restoreFolder()
    }

    // MARK: - Folder

    func choose(_ url: URL) {
        let started = url.startAccessingSecurityScopedResource()
        log("Picked. startAccessing=\(started)")
        folder.map { $0.stopAccessingSecurityScopedResource() }
        folder = url
        // What was confirmed in the previous folder says nothing about this one.
        marker = nil
        confirmedBy = []
        lastSummary = ""
        saveBookmark(of: url)
        run { $0.describe() }
        watch(true)
    }

    private func saveBookmark(of url: URL) {
        do {
            #if os(macOS)
                let data = try url.bookmarkData(options: .withSecurityScope)
            #else
                let data = try url.bookmarkData(options: .minimalBookmark)
            #endif
            defaults.set(data, forKey: "bookmark")
            defaults.set(Self.build, forKey: "bookmarkBuild")
            log("Bookmark saved, \(data.count) bytes")
        } catch {
            log("✗ Bookmark not created: \(FolderProbe.text(error))")
        }
    }

    private func restoreFolder() {
        guard let data = defaults.data(forKey: "bookmark") else { return log("No bookmark: choose the folder") }
        do {
            var stale = false
            #if os(macOS)
                let url = try URL(resolvingBookmarkData: data, options: .withSecurityScope, bookmarkDataIsStale: &stale)
            #else
                let url = try URL(resolvingBookmarkData: data, bookmarkDataIsStale: &stale)
            #endif
            let started = url.startAccessingSecurityScopedResource()
            log(
                "Bookmark made by build \(defaults.string(forKey: "bookmarkBuild") ?? "?") resolved."
                    + " stale=\(stale) startAccessing=\(started)")
            folder = url
            if stale { saveBookmark(of: url) }
            let own = marker
            run { probe in
                probe.describe()
                try probe.verifyAccess(expecting: own)
            }
            // A new nonce: the exchange must be confirmed again by the other device, with this launch's access.
            if own != nil { writeMarker() }
        } catch {
            log("✗ Bookmark not resolved: \(FolderProbe.text(error))")
        }
    }

    /// Reports changes of the folder. It must not stay registered in the background on iOS.
    func watch(_ active: Bool) {
        presenter.map(NSFileCoordinator.removeFilePresenter)
        presenter = nil
        guard active, let folder else { return }
        let presenter = FolderPresenter(folder) { [weak self] name in
            Task { @MainActor in self?.log("Presenter: \(name) changed") }
        }
        NSFileCoordinator.addFilePresenter(presenter)
        self.presenter = presenter
    }

    // MARK: - Actions

    func writeMarker() {
        let old = marker
        let new = Marker(
            deviceID: deviceID, deviceName: deviceName, nonce: UUID(), generation: (old?.generation ?? 0) + 1,
            writtenAt: .now, build: Self.build, seen: old?.seen ?? [:])
        marker = new
        confirmedBy = []
        lastSummary = ""
        run { try $0.writeMarker(new) }
    }

    /// Reads the other devices' markers and repeats their nonces in this device's. Writes only when something changed.
    func check(quiet: Bool = false) {
        guard folder != nil, !(quiet && isWorking) else { return }
        let own = marker
        let id = deviceID
        run { probe in
            let others = try probe.otherMarkers(than: id)
            var updated = own
            for other in others { updated?.seen[other.deviceID.uuidString] = other.nonce }
            if var updated, updated != own {
                updated.generation += 1
                updated.writtenAt = .now
                try probe.writeMarker(updated)
                let written = updated
                await MainActor.run {
                    // A new marker or another folder came meanwhile: this one is out of date.
                    if self.marker == own { self.marker = written }
                }
            }
            await MainActor.run { self.report(others, own: own, quiet: quiet) }
        }
    }

    private func report(_ others: [Marker], own: Marker?, quiet: Bool) {
        guard marker?.nonce == own?.nonce else { return }
        confirmedBy = others.filter { $0.seen[deviceID.uuidString] == own?.nonce && own != nil }.map(\.deviceName)
        let summary = others.map { other in
            let confirmed = own != nil && other.seen[deviceID.uuidString] == own?.nonce
            return "\(other.deviceName): generation \(other.generation), nonce \(other.nonce.uuidString.prefix(8)),"
                + " \(confirmed ? "✓ has read this device's marker" : "has not read this device's marker yet")"
        }.joined(separator: "\n")
        guard !quiet || summary != lastSummary else { return }
        lastSummary = summary
        log(summary.isEmpty ? "No other device's marker here yet" : summary)
    }

    func writeObject() { run { try $0.writeObject(megabytes: 100) } }
    func verifyObjects() { run { try $0.verifyObjects() } }
    func evictObjects() { run { try $0.evictObjects() } }
    func listStates() { run { try $0.listStates() } }

    @ObservationIgnored private var last: Task<Void, Never>?

    /// One operation at a time, in the order asked.
    private func run(_ work: @escaping @Sendable (FolderProbe) async throws -> Void) {
        guard let folder else { return log("Choose the folder first") }
        let probe = FolderProbe(root: folder) { line in Task { @MainActor in self.log(line) } }
        let previous = last
        isWorking = true
        let task = Task {
            await previous?.value
            await Task.detached {
                do { try await work(probe) } catch { probe.log("✗ \(FolderProbe.text(error))") }
            }.value
        }
        last = task
        Task {
            await task.value
            if last == task { isWorking = false }
        }
    }

    // MARK: - Log

    func log(_ text: String) {
        let time = Date.now.formatted(date: .omitted, time: .standard)
        let new = text.split(separator: "\n").map { "\(time) \($0)" }
        lines += new
        try? (lines.joined(separator: "\n") + "\n").write(to: Self.logFile, atomically: true, encoding: .utf8)
    }

    func clearLog() {
        lines = []
        try? FileManager.default.removeItem(at: Self.logFile)
    }
}

private final class FolderPresenter: NSObject, NSFilePresenter {
    let presentedItemURL: URL?
    let presentedItemOperationQueue = OperationQueue()
    private let changed: @Sendable (String) -> Void

    init(_ url: URL, changed: @escaping @Sendable (String) -> Void) {
        presentedItemURL = url
        self.changed = changed
    }

    func presentedSubitemDidChange(at url: URL) { changed(String(url.lastPathComponent.prefix(12))) }
}
