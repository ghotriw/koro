import Foundation
import Testing

@testable import KoroLibrary

/// A sync folder in a temporary directory, outside iCloud: downloading and eviction are checked on devices only (see
/// experiments/icloud-folder).
private final class TestFolder {
    let root = FileManager.default.temporaryDirectory.appending(
        path: "SyncFolder-\(UUID().uuidString)", directoryHint: .isDirectory)
    var folder: SyncFolder { SyncFolder(root: root) }

    init() throws { try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true) }
    deinit { try? FileManager.default.removeItem(at: root) }

    func path(_ path: String) -> URL { root.appending(path: path) }

    func write(_ text: String, to path: String) throws {
        let url = self.path(path)
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }

    func editManifest(of device: UUID, _ edit: (inout [String: Any]) -> Void) throws {
        let url = path("devices/\(device.uuidString).json")
        var json = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        edit(&json)
        try JSONSerialization.data(withJSONObject: json).write(to: url)
    }
}

private func tombstones(_ ids: [UUID], at date: Date = Date(timeIntervalSinceReferenceDate: 0.1)) -> SyncManifest {
    SyncManifest(
        folders: [], entries: [],
        tombstones: ids.map { .init(id: $0, entityType: "entry", version: 1, deletedAt: date) }, notes: [])
}

@Suite(.temporaryLibrary) struct SyncFolderTests {
    // MARK: Library

    @Test func anEmptyFolderHasNoLibraryUntilOneIsCreated() async throws {
        let test = try TestFolder()
        #expect(try await test.folder.library() == nil)
        let created = try await test.folder.createLibrary()
        #expect(try await test.folder.library() == created)
        await #expect(throws: SyncFolderError.alreadyHasLibrary) { try await test.folder.createLibrary() }
        #expect(try await test.folder.library() == created)
    }

    @Test func aLibraryStillArrivingIsNeitherEmptyNorReplaced() async throws {
        let test = try TestFolder()
        try test.write("{}", to: "devices/\(UUID().uuidString).json")
        await #expect(throws: SyncFolderError.libraryNotHereYet) { try await test.folder.library() }
        await #expect(throws: SyncFolderError.libraryNotHereYet) { try await test.folder.createLibrary() }
    }

    @Test func aFolderWithOtherFilesNeverBecomesALibrary() async throws {
        let test = try TestFolder()
        try test.write("", to: ".DS_Store")
        #expect(try await test.folder.library() == nil)
        try test.write("mine", to: "Books/novel.epub")
        await #expect(throws: SyncFolderError.notEmpty) { try await test.folder.library() }
        await #expect(throws: SyncFolderError.notEmpty) { try await test.folder.createLibrary() }
        #expect(!FileManager.default.fileExists(atPath: test.path("library.json").path))
    }

    @Test func twoLibraryFilesAreReportedInsteadOfChosenFrom() async throws {
        let test = try TestFolder()
        _ = try await test.folder.createLibrary()
        try test.write("{}", to: "library 2.json")
        await #expect(throws: SyncFolderError.severalLibraries) { try await test.folder.library() }
    }

    @Test func aFolderThatIsGoneIsLostAccessNotAnEmptyLibrary() async throws {
        let test = try TestFolder()
        try FileManager.default.removeItem(at: test.root)
        await #expect(throws: SyncFolderError.accessLost) { try await test.folder.library() }
        await #expect(throws: SyncFolderError.accessLost) {
            try await test.folder.manifests(of: UUID(), except: UUID())
        }
    }

    // MARK: Manifests

    @Test func aPublishedManifestIsReadByOtherDevicesOnly() async throws {
        let test = try TestFolder()
        let library = try await test.folder.createLibrary().libraryID
        let (mac, phone, deleted) = (UUID(), UUID(), UUID())
        let date = Date.now
        let generation = try await test.folder.publish(
            tombstones([deleted], at: date), libraryID: library, deviceID: mac, deviceName: "Mac 🎧")
        #expect(generation == 1)

        let seen = try await test.folder.manifests(of: library, except: phone).devices
        #expect(seen.map(\.header.deviceID) == [mac])
        #expect(seen.first?.header.deviceName == "Mac 🎧")
        #expect(seen.first?.manifest.tombstones.first?.id == deleted)
        // To the bit: merging compares dates for equality.
        #expect(seen.first?.manifest.tombstones.first?.deletedAt == date)
        #expect(try await test.folder.manifests(of: library, except: mac).devices.isEmpty)
    }

    @Test func anUnchangedLibraryIsNotPublishedAgainInAnyOrderOfRecords() async throws {
        let test = try TestFolder()
        let library = try await test.folder.createLibrary().libraryID
        let (mac, ids) = (UUID(), [UUID(), UUID(), UUID()])
        func publish(_ manifest: SyncManifest) async throws -> UInt64 {
            try await test.folder.publish(manifest, libraryID: library, deviceID: mac, deviceName: "Mac")
        }
        let file = test.path("devices/\(mac.uuidString).json")
        #expect(try await publish(tombstones(ids)) == 1)
        let bytes = try Data(contentsOf: file)
        #expect(try await publish(tombstones(ids.reversed())) == 1)
        #expect(try Data(contentsOf: file) == bytes)
        #expect(try await publish(tombstones(ids + [UUID()])) == 2)
    }

    @Test func theGenerationGrowsAfterTheFileIsLostOrDamaged() async throws {
        let test = try TestFolder()
        let library = try await test.folder.createLibrary().libraryID
        let mac = UUID()
        try test.write("not a manifest", to: "devices/\(mac.uuidString).json")
        let generation = try await test.folder.publish(
            tombstones([]), libraryID: library, deviceID: mac, deviceName: "Mac", lastGeneration: 7,
            replacesDamaged: true)
        #expect(generation == 8)
    }

    @Test func aFolderRolledBackToAnOldManifestNeverGetsAUsedGenerationAgain() async throws {
        let test = try TestFolder()
        let library = try await test.folder.createLibrary().libraryID
        let mac = UUID()
        func publish(after last: UInt64) async throws -> UInt64 {
            try await test.folder.publish(
                tombstones([]), libraryID: library, deviceID: mac, deviceName: "Mac", lastGeneration: last)
        }
        #expect(try await publish(after: 0) == 1)
        // The device went on to generation 10, and iCloud brought the first file back. It says the same as the library.
        #expect(try await publish(after: 10) == 11)
        #expect(try await publish(after: 11) == 11)
    }

    @Test func oneManifestOfAnotherVersionRefusesAllOfThem() async throws {
        let test = try TestFolder()
        let library = try await test.folder.createLibrary().libraryID
        let (current, newer) = (UUID(), UUID())
        for (id, name) in [(current, "Mac"), (newer, "iPad")] {
            _ = try await test.folder.publish(tombstones([]), libraryID: library, deviceID: id, deviceName: name)
        }
        // Its records are of a shape this version cannot decode: the versions are what must be reported.
        try test.editManifest(of: newer) { json in
            var header = json["header"] as? [String: Any] ?? [:]
            header["projection"] = FormatVersions.projection + 1
            json["header"] = header
            json["manifest"] = "another shape"
        }
        let error = await #expect(throws: FormatVersions.Mismatch.self) {
            try await test.folder.manifests(of: library, except: UUID())
        }
        #expect(error?.format == "text projection")
        #expect(error?.source == "“iPad”")
        #expect(try await test.folder.manifests(of: library, except: newer).devices.count == 1)
    }

    @Test func aManifestWithoutAVersionIsRefused() async throws {
        let test = try TestFolder()
        let library = try await test.folder.createLibrary().libraryID
        let mac = UUID()
        _ = try await test.folder.publish(tombstones([]), libraryID: library, deviceID: mac, deviceName: "Mac")
        try test.editManifest(of: mac) { json in
            var header = json["header"] as? [String: Any] ?? [:]
            header["syncProtocol"] = nil
            json["header"] = header
        }
        await #expect(throws: FormatVersions.Mismatch.self) {
            try await test.folder.manifests(of: library, except: UUID())
        }
    }

    @Test func aManifestUnderAnotherDevicesNameOrOfAnotherLibraryIsRefused() async throws {
        let test = try TestFolder()
        let library = try await test.folder.createLibrary().libraryID
        let (mac, other) = (UUID(), UUID())
        _ = try await test.folder.publish(tombstones([]), libraryID: library, deviceID: mac, deviceName: "Mac")
        await #expect(throws: SyncFolderError.otherLibrary) {
            try await test.folder.manifests(of: UUID(), except: other)
        }
        await #expect(throws: SyncFolderError.otherLibrary) {
            try await test.folder.publish(tombstones([]), libraryID: UUID(), deviceID: other, deviceName: "iPad")
        }
        try FileManager.default.copyItem(
            at: test.path("devices/\(mac.uuidString).json"), to: test.path("devices/\(other.uuidString).json"))
        await #expect(throws: SyncFolderError.damaged("\(other.uuidString).json")) {
            try await test.folder.manifests(of: library, except: mac)
        }
    }

    /// Version 0 is ours: only the contents are damaged then.
    @Test(arguments: [-1, 0, 1]) func onlyADamagedManifestOfItsOwnIsReplacedAndOnlyWhenAsked(version: Int) async throws
    {
        let test = try TestFolder()
        let library = try await test.folder.createLibrary().libraryID
        let mac = UUID()
        func publish(replaces: Bool) async throws -> UInt64 {
            try await test.folder.publish(
                tombstones([]), libraryID: library, deviceID: mac, deviceName: "Mac", replacesDamaged: replaces)
        }
        _ = try await publish(replaces: false)
        try test.editManifest(of: mac) { json in
            var header = json["header"] as? [String: Any] ?? [:]
            header["projection"] = FormatVersions.projection + version
            json["header"] = header
            json["manifest"] = "another shape"
        }
        let file = test.path("devices/\(mac.uuidString).json")
        let before = try Data(contentsOf: file)
        for replaces in version == 0 ? [false] : [false, true] {
            let read = await #expect(throws: (any Error).self) {
                try await test.folder.manifest(of: mac, libraryID: library, replacesDamaged: replaces)
            }
            let written = await #expect(throws: (any Error).self) { try await publish(replaces: replaces) }
            for error in [read, written] {
                #expect(version == 0 ? error as? SyncFolderError == .recordDamaged : error is FormatVersions.Mismatch)
            }
            #expect(try Data(contentsOf: file) == before)
        }
        guard version == 0 else { return }
        #expect(try await test.folder.manifest(of: mac, libraryID: library, replacesDamaged: true) == nil)
        #expect(try await publish(replaces: true) == 2)
        #expect(try await test.folder.manifest(of: mac, libraryID: library) != nil)
    }

    @Test func numbersThatCannotBeCountedOnAreDamage() async throws {
        let test = try TestFolder()
        let library = try await test.folder.createLibrary().libraryID
        let mac = UUID()
        _ = try await test.folder.publish(tombstones([]), libraryID: library, deviceID: mac, deviceName: "Mac")
        try test.editManifest(of: mac) { json in
            var header = json["header"] as? [String: Any] ?? [:]
            header["generation"] = UInt64.max
            json["header"] = header
        }
        await #expect(throws: SyncFolderError.damaged("\(mac.uuidString).json")) {
            try await test.folder.manifests(of: library, except: UUID())
        }
        func publish(replaces: Bool) async throws -> UInt64 {
            try await test.folder.publish(
                tombstones([UUID()]), libraryID: library, deviceID: mac, deviceName: "Mac", lastGeneration: 4,
                replacesDamaged: replaces)
        }
        await #expect(throws: SyncFolderError.recordDamaged) { try await publish(replaces: false) }
        #expect(try await publish(replaces: true) == 5)

        var manifest = tombstones([])
        manifest.tombstones = [.init(id: UUID(), entityType: "entry", version: .max, deletedAt: .now)]
        #expect(!manifest.hasPlausibleVersions && tombstones([UUID()]).hasPlausibleVersions)
    }

    @Test func aManifestThatCameMeanwhileIsNotReplacedUnread() async throws {
        let test = try TestFolder()
        let library = try await test.folder.createLibrary().libraryID
        let mac = UUID()
        func publish(_ ids: [UUID], basis: SyncFolder.Basis?) async throws -> UInt64 {
            try await test.folder.publish(
                tombstones(ids), libraryID: library, deviceID: mac, deviceName: "Mac", basis: basis)
        }
        _ = try await publish([UUID()], basis: .init())
        let first = try await test.folder.manifest(of: mac, libraryID: library)?.header
        _ = try await publish([UUID()], basis: .init(header: first))
        let file = test.path("devices/\(mac.uuidString).json")
        let before = try Data(contentsOf: file)
        for header in [first, nil] {
            await #expect(throws: SyncFolderError.recordChanged) {
                try await publish([UUID()], basis: .init(header: header))
            }
        }
        #expect(try Data(contentsOf: file) == before)
        // One that is gone is written again.
        try FileManager.default.removeItem(at: file)
        // Not under a generation it had, although this device does not remember the last one.
        #expect(try await publish([], basis: .init(header: first)) == 2)
    }

    /// macOS keeps the date and the size of the old version until somebody reads the file.
    @Test func aManifestThatIsOutOfDateHereIsAChangeAlthoughItsDateIsTheSame() async throws {
        let test = try TestFolder()
        let library = try await test.folder.createLibrary().libraryID
        _ = try await test.folder.publish(tombstones([]), libraryID: library, deviceID: UUID(), deviceName: "iPhone")
        let current = try #require(await test.folder.stamp(except: UUID()))
        #expect(await test.folder.stamp(except: UUID()) == current)
        var folder = test.folder
        folder.isLocal = { _ in false }
        let outdated = try #require(await folder.stamp(except: UUID()))
        #expect(outdated != current)
        // One look after another starts nothing more.
        #expect(await folder.stamp(except: UUID()) == outdated)
    }

    @Test func aRenamedCopyOfAManifestIsIgnored() async throws {
        let test = try TestFolder()
        let library = try await test.folder.createLibrary().libraryID
        try test.write("junk", to: "devices/\(UUID().uuidString) 2.json")
        let found = try await test.folder.manifests(of: library, except: UUID())
        #expect(found.devices.isEmpty && found.waiting.isEmpty)
    }

    @Test func ofConflictingVersionsTheHighestGenerationIsTaken() throws {
        let library = UUID()
        let versions = try [UInt64(4), 9, 6].map { generation in
            try DeviceManifest(
                header: .init(
                    libraryID: library, deviceID: UUID(), deviceName: "Mac", generation: generation,
                    publishedAt: .now), manifest: tombstones([])
            ).encoded()
        }
        #expect(SyncFolder.newest(of: versions) == versions[1])
        #expect(SyncFolder.newest(of: [versions[1], Data("junk".utf8)]) == versions[1])
        #expect(SyncFolder.newest(of: [Data("junk".utf8), versions[0]]) == versions[0])
    }

    @Test func aManifestThatNamesARecordTwiceIsDamaged() async throws {
        let test = try TestFolder()
        let (library, device, id) = (try await test.folder.createLibrary().libraryID, UUID(), UUID())
        _ = try await test.folder.publish(
            tombstones([id, id]), libraryID: library, deviceID: device, deviceName: "Mac")
        await #expect(throws: SyncFolderError.damaged("\(device.uuidString).json")) {
            try await test.folder.manifests(of: library, except: UUID())
        }
        await #expect(throws: SyncFolderError.recordDamaged) {
            try await test.folder.manifest(of: device, libraryID: library)
        }
    }

    @Test func aVersionInConflictThatCannotBeReadMakesTheManifestIncomplete() async throws {
        let test = try TestFolder()
        let (library, device) = (try await test.folder.createLibrary().libraryID, UUID())
        for ids in [[UUID()], [UUID()]] {
            _ = try await test.folder.publish(
                tombstones(ids), libraryID: library, deviceID: device, deviceName: "Mac")
        }
        var folder = test.folder
        folder.downloadTimeout = .seconds(1)
        let version = test.path("version")
        folder.conflicts = { _ in [.init(url: version, isLocal: false)] }
        let found = try await folder.manifests(of: library, except: UUID())
        #expect(found.devices.isEmpty && found.waiting == [device])
        // Nothing newer than the last one it published can be in its own.
        #expect(try await folder.manifest(of: device, libraryID: library, lastGeneration: 2) != nil)
        for last in [UInt64(0), 3] {
            await #expect(throws: SyncFolderError.versionNotDownloaded("\(device.uuidString).json")) {
                try await folder.manifest(of: device, libraryID: library, lastGeneration: last)
            }
            #expect(
                try await folder.manifest(
                    of: device, libraryID: library, lastGeneration: last, goesWithout: true)?.header.generation == 2)
        }

        let newer = DeviceManifest(
            header: .init(
                libraryID: library, deviceID: device, deviceName: "Mac", generation: 3, publishedAt: .now),
            manifest: tombstones([UUID()]))
        try newer.encoded().write(to: version)
        #expect(try await folder.manifests(of: library, except: UUID()).devices.map(\.header.generation) == [3])
    }

    @Test func theSameRulesTellWhatIsNewAsTheMerge() {
        let (live, id) = (tombstones([]), UUID())
        func folder(_ name: String, at time: Double, version: Int64 = 1) -> SyncManifest {
            var manifest = live
            manifest.folders = [
                .init(
                    record: FolderRecord(
                        id: id, name: name, createdAt: .distantPast, version: version, observedVersion: 0,
                        updatedAt: Date(timeIntervalSinceReferenceDate: time), iconName: "",
                        coverHash: nil, sortOrder: 0, continuousPlayback: true, lastActivityAt: .distantPast))
            ]
            return manifest
        }
        let old = folder("a", at: 1)
        #expect(!old.isAhead(of: old))
        #expect(folder("a", at: 2).isAhead(of: old) && !old.isAhead(of: folder("a", at: 2)))
        #expect(folder("b", at: 1).isAhead(of: old) && !old.isAhead(of: folder("b", at: 1)))
        #expect(folder("a", at: 0, version: 2).isAhead(of: old))
        // A deletion of the same version wins.
        #expect(tombstones([id]).isAhead(of: old) && !old.isAhead(of: tombstones([id])))
        #expect(!tombstones([id]).isAhead(of: folder("a", at: 1, version: 2)))
    }

    // MARK: Objects

    @Test func anObjectIsPublishedOnceAndFetchedWhole() async throws {
        let test = try TestFolder()
        let data = Data("Привіт 🎧".utf8)
        let hash = FileHashing.sha256(data: data)
        let source = test.path("source.m4a")
        try data.write(to: source)
        #expect(try !test.folder.hasObject(hash))
        #expect(try await test.folder.putObject(hash, from: source))
        #expect(try test.folder.hasObject(hash))
        #expect(try await !test.folder.putObject(hash, from: source))
        #expect(try await !test.folder.putObject(hash, data: data))
        // The library's own file stays where it was.
        #expect(try Data(contentsOf: source) == data)

        let fetched = test.path("fetched")
        try await test.folder.fetchObject(hash, to: fetched)
        #expect(try Data(contentsOf: fetched) == data)
    }

    @Test func contentsOfAnotherHashAreNeitherPublishedNorFetched() async throws {
        let test = try TestFolder()
        let data = Data("text".utf8)
        let hash = FileHashing.sha256(data: data)
        await #expect(throws: SyncFolderError.damaged(hash)) {
            try await test.folder.putObject(hash, data: Data("changed".utf8))
        }
        #expect(try !test.folder.hasObject(hash))

        try test.write("tex", to: "objects/\(hash.prefix(2))/\(hash)")
        let fetched = test.path("fetched")
        await #expect(throws: SyncFolderError.damaged(hash)) { try await test.folder.fetchObject(hash, to: fetched) }
        #expect(!FileManager.default.fileExists(atPath: fetched.path))
        // A device that has the contents repairs an object that was cut off, or damaged at the same size.
        #expect(try await test.folder.putObject(hash, data: data))
        try test.write("tExt", to: "objects/\(hash.prefix(2))/\(hash)")
        #expect(try await test.folder.putObject(hash, data: data))
        try await test.folder.fetchObject(hash, to: fetched)
        #expect(try Data(contentsOf: fetched) == data)
    }

    @Test(arguments: ["", "../../library.json", String(repeating: "A", count: 64), String(repeating: "٣", count: 64)])
    func aNameThatIsNotAHashNeverBecomesAPath(name: String) async throws {
        let test = try TestFolder()
        #expect(throws: SyncFolderError.self) { try test.folder.hasObject(name) }
        await #expect(throws: SyncFolderError.self) {
            try await test.folder.fetchObject(name, to: test.path("fetched"))
        }
    }

    @Test func anObjectThatIsNotThereIsMissing() async throws {
        let test = try TestFolder()
        let hash = FileHashing.sha256(string: "absent")
        await #expect(throws: SyncFolderError.missing(hash)) {
            try await test.folder.fetchObject(hash, to: test.path("fetched"))
        }
    }

    // MARK: Waiting

    @Test(.timeLimit(.minutes(1))) func aFileHeldByAnotherIsBusyAfterTheWaitAndCanBeCancelled() async throws {
        let test = try TestFolder()
        _ = try await test.folder.createLibrary()
        let (held, release) = (DispatchSemaphore(value: 0), DispatchSemaphore(value: 0))
        let file = test.path("library.json")
        let holder = Thread {
            NSFileCoordinator().coordinate(writingItemAt: file, options: .forReplacing, error: nil) { _ in
                held.signal()
                release.wait()
            }
        }
        holder.start()
        await withCheckedContinuation { continuation in
            DispatchQueue.global().async {
                held.wait()
                continuation.resume()
            }
        }
        defer { release.signal() }

        let folder = SyncFolder(root: test.root, accessTimeout: .milliseconds(200))
        await #expect(throws: SyncFolderError.busy("library.json")) { try await folder.library() }

        let waiting = Task { [folder = test.folder] in try await folder.library() }
        try await Task.sleep(for: .milliseconds(100))
        waiting.cancel()
        await #expect(throws: CancellationError.self) { try await waiting.value }
    }
}

@MainActor
@Suite(.temporaryLibrary) struct SyncFolderAccessTests {
    private let suite = "SyncFolderAccess-\(UUID().uuidString)"

    private func access(_ defaults: UserDefaults) -> SyncFolderAccess {
        SyncFolderAccess(defaults: defaults, isCopy: { _ in false })
    }

    @Test func aConnectedFolderOpensAfterARelaunch() async throws {
        let test = try TestFolder()
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let first = access(defaults)
        #expect(try first.restore() == nil)
        let folder = try first.choose(test.root)
        let library = try await folder.createLibrary()
        #expect(first.connection == nil)
        try first.connect(folder, to: library)
        first.published(generation: 3)

        let second = access(defaults)
        let restored = try #require(try second.restore())
        #expect(try await restored.library() == library)
        #expect(second.connection?.generation == 3)
        second.disconnect()
        #expect(try access(defaults).restore() == nil)
        #expect(FileManager.default.fileExists(atPath: test.path("library.json").path))
    }

    @Test func aLostFolderKeepsItsLibraryAndRefusesAnother() async throws {
        let (test, other) = (try TestFolder(), try TestFolder())
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let first = access(defaults)
        let folder = try first.choose(test.root)
        let library = try await folder.createLibrary()
        try first.connect(folder, to: library)
        try FileManager.default.removeItem(at: test.root)

        let second = access(defaults)
        #expect(throws: SyncFolderError.accessLost) { try second.restore() }
        #expect(second.connection?.libraryID == library.libraryID)
        let picked = try second.choose(other.root)
        let another = try await picked.createLibrary()
        #expect(throws: SyncFolderError.otherLibrary) { try second.connect(picked, to: another) }
        #expect(second.folder == nil)
        second.disconnect()
        try second.connect(try second.choose(other.root), to: another)
        #expect(second.connection?.libraryID == another.libraryID)
    }

    @Test func pickingAnotherLibraryByMistakeKeepsTheConnectedFolder() async throws {
        let (test, other) = (try TestFolder(), try TestFolder())
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let access = access(defaults)
        let first = try access.choose(test.root)
        let library = try await first.createLibrary()
        try access.connect(first, to: library)

        let picked = try access.choose(other.root)
        let another = try await picked.createLibrary()
        #expect(access.folder?.root == test.root)
        #expect(throws: SyncFolderError.otherLibrary) { try access.connect(picked, to: another) }
        // Nor does an answer about the first choice connect a later one.
        try access.choose(other.root)
        #expect(throws: SyncFolderError.accessLost) { try access.connect(first, to: library) }
        access.dropChoice()
        let folder = try #require(access.folder)
        #expect(try await folder.library() == library)
    }

    @Test func aFolderInTheTrashIsLostAccess() async throws {
        let test = try TestFolder()
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let first = access(defaults)
        let shared = test.path("Koro")
        try FileManager.default.createDirectory(at: shared, withIntermediateDirectories: true)
        let picked = try first.choose(shared)
        try first.connect(picked, to: try await picked.createLibrary())

        // The bookmark follows the folder, as it does when Finder moves it.
        let trash = test.path(".Trash")
        try FileManager.default.createDirectory(at: trash, withIntermediateDirectories: true)
        try FileManager.default.moveItem(at: shared, to: trash.appending(path: "Koro"))
        #expect(throws: SyncFolderError.accessLost) { try access(defaults).restore() }
    }

    @Test func aCopyInsideAnAppsContainerIsRefused() throws {
        let test = try TestFolder()
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let access = SyncFolderAccess(defaults: defaults, isCopy: { _ in true })
        #expect(throws: SyncFolderError.isCopy) { try access.choose(test.root) }
        #expect(access.folder == nil)

        #if os(macOS)
            let (inside, outside) = (
                "/Users/me/Library/Containers/app/Data/tmp/Koro",
                "/Users/me/Library/Mobile Documents/com~apple~CloudDocs/Koro"
            )
        #else
            let (inside, outside) = (
                "/private/var/mobile/Containers/Data/Application/1/tmp/Koro",
                "/private/var/mobile/Library/Mobile Documents/com~apple~CloudDocs/Koro"
            )
        #endif
        #expect(SyncFolderAccess.isInsideAppContainer(URL(filePath: inside)))
        #expect(!SyncFolderAccess.isInsideAppContainer(URL(filePath: outside)))
    }
}
