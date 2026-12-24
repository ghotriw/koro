import Foundation
import SwiftData
import Synchronization
import Testing

@testable import KoroLibrary

@MainActor
@Suite(.serialized, .temporaryLibrary) struct FolderSyncControllerTests {
    /// A device: its library, its settings and its controller.
    private final class Device {
        let context: ModelContext
        let access: SyncFolderAccess
        let controller: FolderSyncController
        let activity = LibraryActivity()
        let itemsInUse = ItemsInUse()
        let defaults: UserDefaults
        private let suite = "FolderSyncController-\(UUID().uuidString)"
        private let id = UUID()

        init() throws {
            context = ModelContext(
                try ModelContainer(
                    for: Schema(LibrarySchema.models), configurations: ModelConfiguration(isStoredInMemoryOnly: true)))
            defaults = try #require(UserDefaults(suiteName: suite))
            access = SyncFolderAccess(defaults: defaults, isCopy: { _ in false })
            controller = FolderSyncController(
                access: access, deviceID: { [id] in id }, defaults: defaults, activity: activity,
                itemsInUse: itemsInUse)
        }

        /// The app started again with the same settings.
        func relaunched() -> FolderSyncController {
            FolderSyncController(
                access: SyncFolderAccess(defaults: defaults, isCopy: { _ in false }), deviceID: { [id] in id },
                defaults: defaults,
                activity: activity, itemsInUse: itemsInUse)
        }

        func addEntry(_ title: String) throws {
            let entry = Entry(title: title, body: title)
            entry.recordBodyIdentity()
            context.insert(entry)
            try context.save()
        }

        func titles() throws -> Set<String> { Set(try context.fetch(FetchDescriptor<Entry>()).map(\.title)) }

        deinit { UserDefaults().removePersistentDomain(forName: suite) }
    }

    private func makeFolder() throws -> URL {
        let url = URL.temporaryDirectory.appending(path: "Shared-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// An automatic sync can begin while the user reads the question.
    @Test func whatTheUserConfirmedWaitsForTheSyncThatRuns() async throws {
        let (mac, phone, folder) = (try Device(), try Device(), try makeFolder())
        defer { try? FileManager.default.removeItem(at: folder) }
        try mac.addEntry("Entry")
        await mac.controller.choose(folder)
        await mac.controller.createLibrary()
        await mac.controller.sync(mac.context)?.value
        await phone.controller.choose(folder)
        phone.controller.join()
        await phone.controller.sync(phone.context)?.value
        await mac.controller.sync(mac.context)?.value
        let other = try #require(mac.controller.summary?.devices.first)

        let running = try #require(mac.controller.sync(mac.context))
        #expect(mac.controller.sync(mac.context, forgets: other) == nil)
        await running.value
        await mac.controller.task?.value
        #expect(mac.controller.summary?.devices.isEmpty == true && mac.controller.notForgotten == nil)
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.appending(path: "devices").path).count == 1)
    }

    @Test func aDeviceWhoseManifestIsNotHereIsListedAndCanBeForgotten() async throws {
        let (mac, phone, folder) = (try Device(), try Device(), try makeFolder())
        defer { try? FileManager.default.removeItem(at: folder) }
        await mac.controller.choose(folder)
        await mac.controller.createLibrary()
        await phone.controller.choose(folder)
        phone.controller.join()
        await phone.controller.sync(phone.context)?.value
        await mac.controller.sync(mac.context)?.value
        let known = try #require(mac.controller.summary?.devices.first)
        #expect(known.publishedAt != nil)

        // It is listed and its contents cannot be read.
        let file = folder.appending(path: "devices/\(known.id.uuidString).json")
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: file.path)
        await mac.controller.sync(mac.context, forgets: known)?.value
        #expect(mac.controller.notForgotten?.problem == .isArriving)
        let waiting = try #require(mac.controller.summary?.devices.first)
        #expect(waiting.id == known.id && waiting.name == known.name && waiting.publishedAt == nil)

        await mac.controller.sync(mac.context, forgets: waiting, forgetsAnyway: true)?.value
        #expect(mac.controller.summary?.devices.isEmpty == true && mac.controller.error == nil)
        #expect(!FileManager.default.fileExists(atPath: file.path))
    }

    @Test func aLostDeviceWhoseRecordIsDamagedCanBeForgotten() async throws {
        let (mac, phone, folder) = (try Device(), try Device(), try makeFolder())
        defer { try? FileManager.default.removeItem(at: folder) }
        await phone.controller.choose(folder)
        await phone.controller.createLibrary()
        try phone.addEntry("From the phone")
        await phone.controller.sync(phone.context)?.value
        await mac.controller.choose(folder)
        guard case .library = mac.controller.found else {
            Issue.record("The library was not found")
            return
        }
        mac.controller.join()
        await mac.controller.sync(mac.context)?.value
        let known = try #require(mac.controller.devices.first)
        let file = folder.appending(path: "devices/\(known.id.uuidString).json")
        try Data("cut".utf8).write(to: file)

        // Started again: the list is there although no sync ends well.
        let controller = mac.relaunched()
        controller.open()
        await controller.sync(mac.context)?.value
        #expect(controller.error != nil && controller.summary == nil)
        let lost = try #require(controller.devices.first)
        #expect(lost.id == known.id && lost.name == known.name)

        await controller.sync(mac.context, forgets: lost)?.value
        #expect(controller.notForgotten?.problem == .isUnusable)
        #expect(FileManager.default.fileExists(atPath: file.path))
        controller.notForgotten = nil
        await controller.sync(mac.context, forgets: lost, forgetsAnyway: true)?.value
        #expect(controller.error == nil && controller.devices.isEmpty && controller.notForgotten == nil)
        #expect(!FileManager.default.fileExists(atPath: file.path))
        #expect(try mac.titles() == ["From the phone"])
    }

    @Test func stoppingASyncDropsWhatTheUserAskedForMeanwhile() async throws {
        let (mac, phone, folder) = (try Device(), try Device(), try makeFolder())
        defer { try? FileManager.default.removeItem(at: folder) }
        await mac.controller.choose(folder)
        await mac.controller.createLibrary()
        await phone.controller.choose(folder)
        phone.controller.join()
        await phone.controller.sync(phone.context)?.value
        await mac.controller.sync(mac.context)?.value
        let other = try #require(mac.controller.devices.first)

        let running = try #require(mac.controller.sync(mac.context))
        mac.controller.sync(mac.context, forgets: other, forgetsAnyway: true)
        mac.controller.cancel()
        await running.value
        #expect(!mac.controller.isSyncing)
        await mac.controller.task?.value
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.appending(path: "devices").path).count == 2)
    }

    @Test func aFolderPickedDuringASyncIsOpenedAfterIt() async throws {
        let (device, folder, other) = (try Device(), try makeFolder(), try makeFolder())
        defer { for url in [folder, other] { try? FileManager.default.removeItem(at: url) } }
        await device.controller.choose(folder)
        await device.controller.createLibrary()
        for cancels in [true, false] {
            try device.addEntry("Entry")
            let running = try #require(device.controller.sync(device.context))
            let choosing = Task { await device.controller.choose(other) }
            while !device.controller.waitsToChoose { await Task.yield() }
            if cancels { device.controller.cancelChoice() }
            await choosing.value
            await running.value
            #expect(device.controller.found == (cancels ? nil : .nothing))
            #expect(!device.controller.waitsToChoose && device.controller.summary != nil)
        }
    }

    @Test func theDevicesIDOutlivesALaunchBeforeTheFirstUnlock() throws {
        let suite = "DeviceIdentity-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { UserDefaults().removePersistentDomain(forName: suite) }
        #expect(DeviceIdentity.id(vendor: nil, in: defaults) == nil)
        let vendor = UUID()
        let id = try #require(DeviceIdentity.id(vendor: vendor, in: defaults))
        #expect(DeviceIdentity.id(vendor: nil, in: defaults) == id)
        #expect(DeviceIdentity.id(vendor: vendor, in: defaults) == id)
        // Settings that came from another device.
        #expect(DeviceIdentity.id(vendor: UUID(), in: defaults) != id)
    }

    @Test func withoutAnIDNothingIsSynced() async throws {
        let (device, folder) = (try Device(), try makeFolder())
        defer { try? FileManager.default.removeItem(at: folder) }
        var id: UUID?
        let controller = FolderSyncController(
            access: device.access, deviceID: { id }, defaults: device.defaults, activity: device.activity,
            itemsInUse: device.itemsInUse)
        #expect(controller.audioObstacle != nil)
        await controller.choose(folder)
        await controller.createLibrary()
        #expect(controller.audioObstacle == nil)
        controller.syncsAudio = false
        #expect(controller.audioObstacle != nil)
        #expect(controller.sync(device.context) == nil && controller.error != nil && !controller.isSyncing)
        id = UUID()
        await controller.sync(device.context)?.value
        #expect(controller.error == nil && controller.summary != nil)
    }

    @Test func aRecordThatCannotBeReadStopsTheSyncUntilTheUserHasItReplaced() async throws {
        let (mac, phone, folder) = (try Device(), try Device(), try makeFolder())
        defer { try? FileManager.default.removeItem(at: folder) }
        try mac.addEntry("From the Mac")
        await mac.controller.choose(folder)
        await mac.controller.createLibrary()
        await mac.controller.sync(mac.context)?.value
        let devices = folder.appending(path: "devices")
        let file = devices.appending(
            path: try #require(try FileManager.default.contentsOfDirectory(atPath: devices.path).first))
        await phone.controller.choose(folder)
        phone.controller.join()
        try phone.addEntry("From the phone")
        await phone.controller.sync(phone.context)?.value
        #expect(!mac.controller.canReplaceRecord)

        let damaged = Data("not a manifest".utf8)
        try damaged.write(to: file)
        for _ in 0..<2 {
            await mac.controller.sync(mac.context)?.value
            #expect(mac.controller.error == SyncFolderError.recordDamaged.localizedDescription)
            #expect(mac.controller.canReplaceRecord)
            // Before anything changes, here or there.
            #expect(try mac.titles() == ["From the Mac"])
            #expect(try Data(contentsOf: file) == damaged)
        }
        await mac.controller.sync(mac.context, replacesRecord: true)?.value
        #expect(mac.controller.error == nil && !mac.controller.canReplaceRecord)
        #expect(try mac.titles() == ["From the Mac", "From the phone"])
        await phone.controller.sync(phone.context)?.value
        #expect(phone.controller.error == nil)
    }

    @Test func aVersionThatNeverComesIsWaitedForOnlySoLong() {
        let start = Date(timeIntervalSince1970: 1_000_000)
        let day = FolderSyncController.UnreadVersion.longEnough
        var unread = FolderSyncController.UnreadVersion(now: start)
        for _ in 0..<2 { unread.add(now: start) }
        #expect(!unread.isGivenUp(now: start + 2 * day))
        unread.add(now: start)
        #expect(!unread.isGivenUp(now: start + day - 1) && unread.isGivenUp(now: start + day))
    }

    @Test func twoDevicesShareAFolderOneCreatedAndTheOtherJoined() async throws {
        let (mac, phone, folder) = (try Device(), try Device(), try makeFolder())
        defer { try? FileManager.default.removeItem(at: folder) }
        try mac.addEntry("From the Mac")
        try phone.addEntry("From the phone")

        await mac.controller.choose(folder)
        // Nothing happens to the folder until the user decides.
        #expect(mac.controller.found == .nothing && !mac.controller.isConnected && !mac.controller.canSync)
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty)
        await mac.controller.createLibrary()
        #expect(mac.controller.isConnected && mac.controller.found == nil && mac.controller.error == nil)
        await mac.controller.sync(mac.context)?.value
        while mac.controller.usage == nil { await Task.yield() }
        #expect(mac.controller.usage?.total == Int64("From the Mac".utf8.count))

        await phone.controller.choose(folder)
        guard case .library = phone.controller.found else {
            Issue.record("The library was not found: \(String(describing: phone.controller.found))")
            return
        }
        phone.controller.join()
        await phone.controller.sync(phone.context)?.value
        await mac.controller.sync(mac.context)?.value
        #expect(try mac.titles() == ["From the Mac", "From the phone"])
        #expect(try phone.titles() == mac.titles())
        #expect(mac.controller.summary?.devices.count == 1 && mac.controller.summary?.missing == 0)
        #expect(!mac.controller.isSyncing && mac.controller.error == nil && mac.activity.isIdle)
    }

    @Test func aConnectedFolderIsOpenedAfterARelaunchAndAsksNothingWhenChosenAgain() async throws {
        let (device, folder) = (try Device(), try makeFolder())
        defer { try? FileManager.default.removeItem(at: folder) }
        await device.controller.choose(folder)
        await device.controller.createLibrary()
        await device.controller.sync(device.context)?.value
        let generation = device.access.connection?.generation
        #expect(generation == 1)

        let controller = device.relaunched()
        #expect(controller.isConnected && !controller.canSync)
        controller.open()
        #expect(controller.canSync && controller.folderName == folder.lastPathComponent)
        await controller.choose(folder)
        #expect(controller.found == nil && controller.canSync)
        await controller.sync(device.context)?.value
        #expect(controller.error == nil && controller.summary != nil)
    }

    @Test func aFolderOfAnotherLibraryIsRefusedUntilSyncingStops() async throws {
        let (device, first, second) = (try Device(), try makeFolder(), try makeFolder())
        defer { for url in [first, second] { try? FileManager.default.removeItem(at: url) } }
        _ = try await SyncFolder(root: second).createLibrary()
        await device.controller.choose(first)
        await device.controller.createLibrary()

        await device.controller.choose(second)
        device.controller.join()
        #expect(device.controller.error == SyncFolderError.otherLibrary.localizedDescription)
        #expect(device.controller.canSync && device.controller.folderName == first.lastPathComponent)

        device.controller.disconnect()
        #expect(!device.controller.isConnected && device.controller.error == nil)
        await device.controller.choose(second)
        device.controller.join()
        #expect(device.controller.folderName == second.lastPathComponent && device.controller.canSync)
    }

    @Test func aLostFolderIsReportedAndCanBeChosenAgain() async throws {
        let (device, folder) = (try Device(), try makeFolder())
        await device.controller.choose(folder)
        await device.controller.createLibrary()
        try FileManager.default.removeItem(at: folder)
        await device.controller.sync(device.context)?.value
        #expect(device.controller.error == SyncFolderError.accessLost.localizedDescription)
        #expect(device.controller.isConnected && !device.controller.isSyncing)
        let controller = device.relaunched()
        controller.open()
        #expect(controller.error == SyncFolderError.accessLost.localizedDescription && !controller.canSync)
    }

    @Test func audioStaysOutOfTheFolderWhenItIsOff() async throws {
        let (device, folder) = (try Device(), try makeFolder())
        let entry = Entry(title: "Sound", body: "alpha beta gamma")
        entry.recordBodyIdentity()
        let file = LibraryFiles.current.documents.appending(path: "\(UUID().uuidString).m4a")
        try Data("speech".utf8).write(to: file)
        defer { for url in [folder, file] { try? FileManager.default.removeItem(at: url) } }
        entry.audioFileName = file.lastPathComponent
        entry.localAudioState = .available
        let hash = FileHashing.sha256(string: "speech")
        try entry.timeAudio(hash: hash)
        device.context.insert(entry)

        device.controller.syncsAudio = false
        #expect(!device.relaunched().syncsAudio)
        await device.controller.choose(folder)
        await device.controller.createLibrary()
        await device.controller.sync(device.context)?.value
        #expect(try !SyncFolder(root: folder).hasObject(hash))
        #expect(device.controller.summary?.omitted == 0)
        device.controller.syncsAudio = true
        await device.controller.sync(device.context)?.value
        #expect(try SyncFolder(root: folder).hasObject(hash))
    }

    @Test func aSyncThatIsStoppedOrDisconnectedReportsNoError() async throws {
        let (device, folder) = (try Device(), try makeFolder())
        defer { try? FileManager.default.removeItem(at: folder) }
        for index in 0..<20 { try device.addEntry("Entry \(index)") }
        await device.controller.choose(folder)
        await device.controller.createLibrary()
        let stopped = device.controller.sync(device.context)
        #expect(device.controller.sync(device.context) == nil)
        device.controller.cancel()
        await stopped?.value
        #expect(device.controller.error == nil && device.controller.canSync && device.controller.summary == nil)

        let dropped = device.controller.sync(device.context)
        device.controller.disconnect()
        await dropped?.value
        #expect(!device.controller.isSyncing && !device.controller.isConnected && device.controller.summary == nil)
    }

    /// On the only device, its own manifest is all that names the records.
    @Test func aDeviceWhoseLibraryWasErasedGetsItBackFromWhatItPublished() async throws {
        let (device, folder) = (try Device(), try makeFolder())
        defer { try? FileManager.default.removeItem(at: folder) }
        try device.addEntry("Kept in the folder")
        try device.addEntry("Deleted")
        await device.controller.choose(folder)
        await device.controller.createLibrary()
        await device.controller.sync(device.context)?.value
        let deleted = try #require(
            try device.context.fetch(FetchDescriptor<Entry>()).first { $0.title == "Deleted" })
        try DeletionService.delete(deleted, in: device.context)
        await device.controller.sync(device.context)?.value

        for disconnects in [true, false] {
            // Erased from the app, or the store was lost and made anew while the folder stayed connected.
            let context = ModelContext(
                try ModelContainer(
                    for: Schema(LibrarySchema.models), configurations: ModelConfiguration(isStoredInMemoryOnly: true)))
            let controller = device.relaunched()
            if disconnects {
                controller.disconnect()
                await controller.choose(folder)
                controller.join()
            } else {
                controller.open()
            }
            await controller.sync(context)?.value
            #expect(controller.error == nil)
            #expect(try context.fetch(FetchDescriptor<Entry>()).map(\.title) == ["Kept in the folder"])
            #expect(controller.summary?.devices.isEmpty == true)
        }
    }

    private func addSound(to device: Device, id: UUID = UUID(), bytes: String) throws -> (Entry, URL) {
        let entry = Entry(id: id, title: "Sound", body: "alpha beta gamma")
        entry.recordBodyIdentity()
        let file = LibraryFiles.current.documents.appending(path: "\(UUID().uuidString).m4a")
        try Data(bytes.utf8).write(to: file)
        entry.audioFileName = file.lastPathComponent
        entry.localAudioState = .available
        try entry.timeAudio(hash: FileHashing.sha256(string: bytes))
        entry.audioOrigin = SpeechInput.origin(
            textIdentity: entry.textIdentity, voice: "af_heart", speed: 1, modelVersion: "r")
        entry.version = 2
        device.context.insert(entry)
        try device.context.save()
        return (entry, file)
    }

    @Test func audioThatIsNotSharedIsNotReportedAsOnItsWay() async throws {
        let (mac, phone, folder) = (try Device(), try Device(), try makeFolder())
        let (_, file) = try addSound(to: mac, bytes: "speech")
        defer { for url in [folder, file] { try? FileManager.default.removeItem(at: url) } }
        mac.controller.syncsAudio = false
        await mac.controller.choose(folder)
        await mac.controller.createLibrary()
        await mac.controller.sync(mac.context)?.value
        await phone.controller.choose(folder)
        phone.controller.join()
        for _ in 0..<2 {
            await phone.controller.sync(phone.context)?.value
            #expect(phone.controller.summary?.missing == 0)
        }
        #expect(try phone.context.fetch(FetchDescriptor<Entry>()).first?.localAudioState == .missing)
    }

    @Test func withAudioOffAnEntryWithoutAudioTakesTheRecordAndNotTheFile() async throws {
        let (mac, phone, folder) = (try Device(), try Device(), try makeFolder())
        let (sound, file) = try addSound(to: mac, bytes: "speech")
        defer { for url in [folder, file] { try? FileManager.default.removeItem(at: url) } }
        let text = Entry(id: sound.id, title: "Text only", body: "alpha beta gamma")
        text.recordBodyIdentity()
        phone.context.insert(text)
        try phone.context.save()
        phone.controller.syncsAudio = false
        await mac.controller.choose(folder)
        await mac.controller.createLibrary()
        await mac.controller.sync(mac.context)?.value
        await phone.controller.choose(folder)
        phone.controller.join()
        await phone.controller.sync(phone.context)?.value
        #expect(text.title == "Sound" && text.audioHash == sound.audioHash && text.version == 2)
        #expect(text.localAudioState == .missing && text.audioFileURL == nil && text.timingsAreCurrent)

        phone.controller.syncsAudio = true
        await phone.controller.sync(phone.context)?.value
        #expect(text.localAudioState == .available)
        if let url = text.audioFileURL { try FileManager.default.removeItem(at: url) }
    }

    @Test func cancellingWhileALibraryIsCreatedConnectsNothing() async throws {
        let (device, folder, other) = (try Device(), try makeFolder(), try makeFolder())
        defer { for url in [folder, other] { try? FileManager.default.removeItem(at: url) } }
        await device.controller.choose(folder)

        // Another process holds the file, as iCloud can.
        let (held, release) = (DispatchSemaphore(value: 0), DispatchSemaphore(value: 0))
        let file = folder.appending(path: "library.json")
        Thread {
            NSFileCoordinator().coordinate(writingItemAt: file, options: .forReplacing, error: nil) { _ in
                held.signal()
                release.wait()
            }
        }.start()
        await withCheckedContinuation { continuation in
            DispatchQueue.global().async {
                held.wait()
                continuation.resume()
            }
        }
        let creating = Task { await device.controller.createLibrary() }
        while !device.controller.isPreparing { await Task.yield() }
        // A second tap does nothing, and neither does another choice until this one ends.
        await device.controller.createLibrary()
        #expect(device.controller.error == nil)
        device.controller.cancelChoice()
        release.signal()
        await creating.value
        #expect(!device.controller.isConnected && device.controller.error == nil && device.controller.found == nil)

        await device.controller.choose(folder)
        guard case .library = device.controller.found else {
            Issue.record(
                "The library made before the cancel is offered: \(String(describing: device.controller.found))")
            return
        }
    }
}

// MARK: - Automatic sync

@Suite(.temporaryLibrary) struct SyncScheduleTests {
    private let start = ContinuousClock.now

    @Test func changesGoTogetherOnceTheyStopAndAreNotPutOffForEver() {
        var schedule = SyncSchedule()
        #expect(schedule.due == nil)
        schedule.libraryChanged(at: start)
        schedule.libraryChanged(at: start + .seconds(10))
        #expect(schedule.due == start + .seconds(25))
        // Playback saves its place every few seconds.
        for second in stride(from: 20, to: 400, by: 10) { schedule.libraryChanged(at: start + .seconds(second)) }
        #expect(schedule.due == start + .seconds(300))
        schedule.began()
        // Not published before the sync has ended.
        #expect(schedule.due == nil && schedule.hasChanges)
        // A change made while the sync runs is not lost with it.
        schedule.libraryChanged(at: start + .seconds(400))
        schedule.ended(.complete, at: start + .seconds(401))
        #expect(schedule.due == start + .seconds(415))
    }

    @Test func aRunThatBroughtNotEverythingIsRepeatedLessAndLessOften() {
        var schedule = SyncSchedule()
        var waits: [Duration] = []
        for _ in 0..<6 {
            schedule.began()
            schedule.ended(.incomplete, at: start)
            waits.append(schedule.due.map { $0 - start } ?? .zero)
        }
        #expect(waits == [60, 120, 240, 480, 900, 900].map { .seconds($0) })
        schedule.began()
        schedule.ended(.complete, at: start)
        #expect(schedule.due == nil)
        schedule.began()
        schedule.ended(.failed, at: start)
        #expect(schedule.due == start + .seconds(60))
    }

    @Test func aStoppedRunIsNotRepeatedByItself() {
        var schedule = SyncSchedule()
        schedule.began()
        schedule.ended(.stopped, at: start)
        #expect(schedule.due == nil && schedule.isUnfinished)
        // It can have saved the user's changes with its own.
        #expect(schedule.hasChanges)
        schedule.folderChanged(at: start)
        #expect(schedule.due == start + .seconds(5))
    }

    @Test(arguments: [SyncSchedule.End.failed, .stopped]) func changesOfARunThatDidNotPublishAreNotForgotten(
        end: SyncSchedule.End
    ) {
        var schedule = SyncSchedule()
        schedule.libraryChanged(at: start)
        schedule.began()
        schedule.ended(end, at: start)
        // For leaving the app; by itself it only waits for its turn.
        #expect(schedule.hasChanges)
        #expect(schedule.due == (end == .failed ? start + .seconds(60) : nil))
        schedule.began()
        schedule.ended(.incomplete, at: start)
        #expect(!schedule.hasChanges)
    }

    @Test func returningToTheAppTakesWhatTheLastRunLeftAtOnce() {
        var schedule = SyncSchedule()
        schedule.resume(at: start)
        #expect(schedule.due == nil)
        for end in [SyncSchedule.End.stopped, .incomplete, .incomplete, .failed] {
            schedule.began()
            schedule.ended(end, at: start)
        }
        #expect(schedule.due == start + .seconds(240))
        schedule.resume(at: start)
        #expect(schedule.due == start)
        // And the waits start over.
        schedule.began()
        schedule.ended(.incomplete, at: start)
        #expect(schedule.due == start + .seconds(60))
    }
}

@MainActor
@Suite(.serialized, .temporaryLibrary) struct AutomaticSyncTests {
    private final class Device {
        let context: ModelContext
        let controller: FolderSyncController
        let automatic: AutomaticSync
        let defaults: UserDefaults
        private let suite = "AutomaticSync-\(UUID().uuidString)"

        init(quiet: Duration = .milliseconds(200)) throws {
            context = ModelContext(
                try ModelContainer(
                    for: Schema(LibrarySchema.models), configurations: ModelConfiguration(isStoredInMemoryOnly: true)))
            defaults = try #require(UserDefaults(suiteName: suite))
            controller = FolderSyncController(
                access: SyncFolderAccess(defaults: defaults, isCopy: { _ in false }), deviceID: { [id = UUID()] in id },
                defaults: defaults, activity: LibraryActivity(), itemsInUse: ItemsInUse())
            var timing = SyncSchedule.Timing()
            timing.quiet = quiet
            timing.settling = .milliseconds(100)
            timing.interval = .milliseconds(500)
            automatic = AutomaticSync(controller: controller, timing: timing)
            automatic.start(context)
        }

        @discardableResult
        func addEntry(_ title: String) throws -> Entry {
            let entry = Entry(title: title, body: title)
            entry.recordBodyIdentity()
            context.insert(entry)
            try context.save()
            return entry
        }

        func titles() -> Set<String> { Set(((try? context.fetch(FetchDescriptor<Entry>())) ?? []).map(\.title)) }

        deinit { UserDefaults().removePersistentDomain(forName: suite) }
    }

    private func pair() async throws -> (mac: Device, phone: Device, folder: URL) {
        let folder = URL.temporaryDirectory.appending(path: "Auto-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let (mac, phone) = (try Device(), try Device())
        await mac.controller.choose(folder)
        await mac.controller.createLibrary()
        await phone.controller.choose(folder)
        phone.controller.join()
        return (mac, phone, folder)
    }

    private func wait(until condition: () -> Bool) async throws -> Bool {
        for _ in 0..<300 {
            if condition() { return true }
            try await Task.sleep(for: .milliseconds(50))
        }
        return condition()
    }

    private func generations(in folder: URL) throws -> [UInt64] {
        let devices = folder.appending(path: "devices")
        return try FileManager.default.contentsOfDirectory(at: devices, includingPropertiesForKeys: nil)
            .sorted { $0.path < $1.path }.map { try DeviceManifest.header(of: Data(contentsOf: $0)).generation }
    }

    @Test func changesReachTheOtherDeviceByThemselvesAndThenNothingRuns() async throws {
        let (mac, phone, folder) = try await pair()
        defer {
            for device in [mac, phone] { device.automatic.stop() }
            try? FileManager.default.removeItem(at: folder)
        }
        try mac.addEntry("From the Mac")
        #expect(try await wait { phone.titles() == ["From the Mac"] })
        try phone.addEntry("From the phone")
        #expect(try await wait { mac.titles().count == 2 })

        // The devices do not answer each other for ever, and a sync's own saves start no other.
        try await Task.sleep(for: .seconds(2))
        let (settled, dates) = (try generations(in: folder), [mac, phone].map { $0.controller.summary?.date })
        try await Task.sleep(for: .seconds(2))
        #expect(try generations(in: folder) == settled)
        #expect([mac, phone].map { $0.controller.summary?.date } == dates)
    }

    @Test func turnedOffItWaitsForTheUser() async throws {
        let (mac, phone, folder) = try await pair()
        defer {
            for device in [mac, phone] { device.automatic.stop() }
            try? FileManager.default.removeItem(at: folder)
        }
        #expect(try await wait { mac.controller.summary != nil && phone.controller.summary != nil })
        #expect(try await wait { !phone.controller.isSyncing })
        phone.controller.syncsAutomatically = false
        try mac.addEntry("Later")
        try await Task.sleep(for: .seconds(2))
        #expect(phone.titles().isEmpty)
        await phone.controller.sync(phone.context)?.value
        #expect(phone.titles() == ["Later"])
    }

    @Test func whatAScreenShowsIsDeletedOnlyAfterItIsClosed() async throws {
        let (mac, phone, folder) = try await pair()
        defer {
            for device in [mac, phone] { device.automatic.stop() }
            try? FileManager.default.removeItem(at: folder)
        }
        let entry = try mac.addEntry("Open")
        try mac.addEntry("Closed")
        #expect(try await wait { phone.titles().count == 2 })
        let id = entry.id
        for device in [mac, phone] { device.controller.syncsAutomatically = false }
        #expect(try await wait { !mac.controller.isSyncing && !phone.controller.isSyncing })

        for entry in try mac.context.fetch(FetchDescriptor<Entry>()) {
            try DeletionService.delete(entry, in: mac.context)
        }
        try mac.context.save()
        await mac.controller.sync(mac.context)?.value
        var hold: ItemsInUse.Hold? = ItemsInUse.Hold([id], in: phone.controller.itemsInUse)
        await phone.controller.sync(phone.context)?.value
        #expect(phone.titles() == ["Open"] && hold != nil)
        // It does not come back to the device that deleted it.
        await mac.controller.sync(mac.context)?.value
        #expect(mac.titles().isEmpty)

        hold = nil
        await phone.controller.sync(phone.context)?.value
        #expect(phone.titles().isEmpty)
        #expect(try phone.context.fetch(FetchDescriptor<Tombstone>()).contains { $0.id == id })
    }

    @Test func anEditMadeWhileADeletionWaitsIsKept() async throws {
        let (mac, phone, folder) = try await pair()
        defer {
            for device in [mac, phone] { device.automatic.stop() }
            try? FileManager.default.removeItem(at: folder)
        }
        let id = try mac.addEntry("Open").id
        #expect(try await wait { phone.titles().count == 1 })
        for device in [mac, phone] { device.controller.syncsAutomatically = false }
        #expect(try await wait { !mac.controller.isSyncing && !phone.controller.isSyncing })
        try DeletionService.delete(try #require(try mac.context.fetch(FetchDescriptor<Entry>()).first), in: mac.context)
        try mac.context.save()
        await mac.controller.sync(mac.context)?.value

        var hold: ItemsInUse.Hold? = ItemsInUse.Hold([id], in: phone.controller.itemsInUse)
        await phone.controller.sync(phone.context)?.value
        let entry = try #require(try phone.context.fetch(FetchDescriptor<Entry>()).first)
        entry.title = "Edited"
        entry.markAsUpdated()
        try phone.context.save()
        #expect(hold != nil)
        hold = nil
        await phone.controller.sync(phone.context)?.value
        #expect(phone.titles() == ["Edited"])
        await mac.controller.sync(mac.context)?.value
        #expect(mac.titles() == ["Edited"])
    }

    @Test func quittingPublishesWhatWasJustSaved() async throws {
        let folder = URL.temporaryDirectory.appending(path: "Auto-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        // Its turn would come in an hour.
        let device = try Device(quiet: .seconds(3600))
        defer {
            device.automatic.stop()
            try? FileManager.default.removeItem(at: folder)
        }
        #expect(device.automatic.finish() == nil)
        await device.controller.choose(folder)
        await device.controller.createLibrary()
        #expect(try await wait { device.controller.summary != nil && !device.controller.isSyncing })
        #expect(device.automatic.finish() == nil)
        let before = try generations(in: folder)
        try device.addEntry("Just now")
        await device.automatic.finish()?.value
        #expect(try generations(in: folder) == before.map { $0 + 1 })
        #expect(device.automatic.finish() == nil)
    }
}

// MARK: - Space

@MainActor
@Suite(.temporaryLibrary) struct SyncFolderSpaceTests {
    @Test func onlyCopiesThatICloudHasAreRemovedAndManifestsStay() async throws {
        let root = URL.temporaryDirectory.appending(path: "Space-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        var folder = SyncFolder(root: root)
        _ = try await folder.createLibrary()
        var hashes: [String] = []
        for text in ["one", "two!", "three"] {
            hashes.append(FileHashing.sha256(string: text))
            try await folder.putObject(hashes.last!, data: Data(text.utf8))
        }
        // Not an object, so nobody's to touch.
        try Data("x".utf8).write(to: root.appending(path: "objects/\(hashes[0].prefix(2))/note.txt"))

        let away = Mutex(Set<String>())
        let (uploading, kept) = (hashes[1], hashes[2])
        folder.isLocal = { file in !away.withLock { $0.contains(file.lastPathComponent) } }
        folder.evict = { file in
            if file.lastPathComponent == uploading { return .notUploaded }
            away.withLock { _ = $0.insert(file.lastPathComponent) }
            return .evicted
        }
        let before = try #require(await folder.usage())
        #expect(before.total == 12 && before.local > 0)
        let freed = await folder.freeLocalCopies(except: [kept])
        #expect(freed.hashes == [hashes[0]] && freed.notUploaded == 1)
        #expect(away.withLock { $0 } == [hashes[0]])
        let after = try #require(await folder.usage())
        #expect(after.total == 12 && after.local < before.local)
        // A file outside iCloud is never removed.
        #expect(await SyncFolder(root: root).freeLocalCopies(except: []).hashes.isEmpty)
        #expect(FileManager.default.fileExists(atPath: root.appending(path: "library.json").path))
    }
}
