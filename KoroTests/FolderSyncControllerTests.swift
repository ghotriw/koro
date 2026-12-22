import Foundation
import SwiftData
import Testing

@testable import Koro

@MainActor
@Suite(.serialized) struct FolderSyncControllerTests {
    /// A device: its library, its settings and its controller.
    private final class Device {
        let context: ModelContext
        let access: SyncFolderAccess
        let controller: FolderSyncController
        let activity = LibraryActivity()
        let defaults: UserDefaults
        private let suite = "FolderSyncController-\(UUID().uuidString)"
        private let id = UUID()

        init() throws {
            context = ModelContext(
                try ModelContainer(
                    for: Schema(LibrarySchema.models), configurations: ModelConfiguration(isStoredInMemoryOnly: true)))
            defaults = try #require(UserDefaults(suiteName: suite))
            access = SyncFolderAccess(defaults: defaults, isCopy: { _ in false })
            controller = FolderSyncController(access: access, deviceID: id, defaults: defaults, activity: activity)
        }

        /// The app started again with the same settings.
        func relaunched() -> FolderSyncController {
            FolderSyncController(
                access: SyncFolderAccess(defaults: defaults, isCopy: { _ in false }), deviceID: id, defaults: defaults,
                activity: activity)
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
        let file = URL.documentsDirectory.appending(path: "\(UUID().uuidString).m4a")
        try Data("speech".utf8).write(to: file)
        defer { for url in [folder, file] { try? FileManager.default.removeItem(at: url) } }
        entry.audioFileURL = file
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
        DeletionService.delete(deleted, in: device.context)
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
        let file = URL.documentsDirectory.appending(path: "\(UUID().uuidString).m4a")
        try Data(bytes.utf8).write(to: file)
        entry.audioFileURL = file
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
        if let url = text.audioFileURL { try FileManager.default.removeItem(at: AudioLibrary.file(of: url)) }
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
