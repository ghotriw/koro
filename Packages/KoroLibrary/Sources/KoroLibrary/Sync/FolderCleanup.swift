import Foundation

/// Deletes objects that no device's manifest names any more. That is for good, in iCloud and on every device, so it takes
/// every manifest to know. An object can also be new: iCloud may bring it before the manifest that names it. That is why
/// one is deleted only when it has not been needed for a week, or when the user asks.
nonisolated struct FolderCleanup: Sendable {
    let folder: SyncFolder
    /// What this device knows from earlier runs.
    var unneeded = Unneeded()
    /// The user does not want to wait for what an earlier run found, which is what they were shown. Not for what is new:
    /// another device can have put it a moment ago and not named it yet.
    var isImmediate = false

    /// Since when this device has seen objects that nobody names.
    struct Unneeded: Codable, Equatable, Sendable {
        static let grace: TimeInterval = 7 * 24 * 3600
        /// iCloud brings nothing while the app is closed for long, and needs some time after that.
        static let longestGap: TimeInterval = 24 * 3600
        static let warmUp: TimeInterval = 30 * 60

        private(set) var since: [String: Date] = [:]
        /// The looks since the last long gap.
        private var firstLook: Date?
        private var lastLook: Date?

        /// Takes what nobody names now, and returns what nobody has named for long enough.
        mutating func update(_ hashes: Set<String>, now: Date = .now) -> Set<String> {
            since = since.filter { hashes.contains($0.key) }
            for hash in hashes {
                // A clock set back must not keep an object for ever.
                since[hash] = min(since[hash] ?? now, now)
            }
            let gap = lastLook.map { now.timeIntervalSince($0) } ?? .infinity
            if gap > Self.longestGap || gap < 0 { firstLook = now }
            lastLook = now
            guard let firstLook, now.timeIntervalSince(firstLook) >= Self.warmUp else { return [] }
            return Set(since.filter { now.timeIntervalSince($0.value) >= Self.grace }.keys)
        }

        mutating func remove(_ hashes: Set<String>) {
            for hash in hashes { since[hash] = nil }
        }
    }

    struct Outcome: Equatable, Sendable {
        var unneeded: Unneeded
        var deleted = 0
        /// The size of the objects nobody names that are still there.
        var remaining: Int64 = 0
    }

    /// - Parameters:
    ///   - device: this device, which has published.
    ///   - local: what this device's library names, also in records it could not publish.
    /// - Returns: nil when it is not known what is needed. Then nothing is deleted.
    func run(as device: SyncDevice, local: Set<String>, now: Date = .now) async -> Outcome? {
        // The objects first and the manifests after them, both as they are now: an object of a manifest that arrives in
        // between is then not on the list, or named.
        guard let sizes = try? await folder.objects(),
            let all = try? await folder.manifests(of: device.libraryID, except: UUID()), all.waiting.isEmpty,
            all.devices.contains(where: { $0.header.deviceID == device.deviceID }),
            let needed = Self.needed(by: all.devices.map(\.manifest))
        else { return nil }
        let candidates = Set(sizes.keys).subtracting(needed).subtracting(local)
        var outcome = Outcome(unneeded: unneeded)
        let due = outcome.unneeded.update(candidates, now: now)
        let deleted = await folder.deleteObjects(
            isImmediate ? candidates.filter { unneeded.since[$0] != nil } : due)
        outcome.unneeded.remove(deleted)
        outcome.deleted = deleted.count
        outcome.remaining = candidates.subtracting(deleted).reduce(0) { $0 + (sizes[$1] ?? 0) }
        return outcome
    }

    /// The objects the manifests name, or nil when one of them has a book without the list of its files.
    static func needed(by manifests: [SyncManifest]) -> Set<String>? {
        var needed: Set<String> = []
        for manifest in manifests {
            for folder in manifest.folders {
                if let hash = folder.coverHash { needed.insert(hash) }
                guard let hash = folder.bookDataHash else { continue }
                guard let resources = folder.bookResources else { return nil }
                needed.insert(hash)
                needed.formUnion(resources)
            }
            for entry in manifest.entries { needed.formUnion(entry.objects) }
        }
        return needed
    }
}

nonisolated extension SyncManifest.EntryItem {
    /// The objects the record names.
    var objects: [String] {
        [record.bodyHash, record.documentHash, record.tokensHash, record.audioHash].compactMap { $0 }
    }
}

/// Why a device was not forgotten.
public nonisolated enum ForgetProblem: Equatable, Sendable {
    /// It shared something this device does not have: a file that has not come, or a recording of its own.
    case hasMore
    /// Its manifest is not here, or another one came during the sync.
    case isArriving
    /// Its manifest is damaged or of another version, and stops every sync.
    case isUnusable
}

/// Thrown by a sync that cannot go on because of the device it should forget.
nonisolated struct NotForgotten: Error {
    let problem: ForgetProblem
}
