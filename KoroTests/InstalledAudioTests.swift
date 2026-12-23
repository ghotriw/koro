import BookImport
import Foundation
import SwiftData
import Testing
import ZIPFoundation

@testable import Koro

/// ZIPFoundation has one too.
private typealias Entry = Koro.Entry

/// Installed audio always has word timings of its text, and a recording of the user is never lost without consent.

@MainActor
private final class Device {
    let context: ModelContext
    private(set) var entry: Entry!
    private var files: [URL] = []

    init() throws {
        context = ModelContext(
            try ModelContainer(
                for: Folder.self, Entry.self, Tombstone.self, Note.self,
                configurations: ModelConfiguration(isStoredInMemoryOnly: true)))
    }

    /// An entry of "alpha beta gamma" with audio "A".
    @discardableResult
    func addEntry(id: UUID = UUID(), recording: Bool, hasFile: Bool = true) throws -> Entry {
        let entry = Entry(id: id, title: "Entry", body: "alpha beta gamma")
        entry.version = 1
        if hasFile {
            let file = URL.documentsDirectory.appending(path: "\(UUID().uuidString).m4a")
            try Data("A".utf8).write(to: file)
            files.append(file)
            entry.audioFileURL = file
        }
        try entry.timeAudio(hash: FileHashing.sha256(data: Data("A".utf8)))
        entry.fileSize = 1
        entry.audioOrigin =
            recording
            ? .userFile(name: "a.mp3")
            : SpeechInput.origin(textIdentity: entry.textIdentity, voice: "af_heart", speed: 1, modelVersion: "r")
        context.insert(entry)
        try context.save()
        self.entry = entry
        return entry
    }

    /// Gives the entry other audio, as generating speech or aligning a file does.
    func replaceAudio(with bytes: String, recording: Bool) throws {
        let staged = URL.temporaryDirectory.appending(path: UUID().uuidString)
        try Data(bytes.utf8).write(to: staged)
        let destination = URL.documentsDirectory.appending(path: "\(UUID().uuidString).m4a")
        files.append(destination)
        try AudioLibrary.installTimed(
            staged, as: destination, in: entry, hash: FileHashing.sha256(data: Data(bytes.utf8)),
            update: {
                $0.audioOrigin =
                    recording
                    ? .userFile(name: "\(bytes).mp3")
                    : SpeechInput.origin(
                        textIdentity: $0.textIdentity, voice: "af_heart", speed: 1, modelVersion: "r")
                $0.markAsUpdated()
            }, commit: { try context.save() })
    }

    /// The same entry as text alone, on a device that never knew any audio of it.
    func addText(_ body: String, id: UUID) throws {
        let entry = Entry(id: id, title: "Entry", body: body)
        entry.version = 5
        entry.recordBodyIdentity()
        context.insert(entry)
        try context.save()
        self.entry = entry
    }

    func holds(_ bytes: String) -> Bool {
        guard let entry, let file = AudioLibrary.existingFile(for: entry) else { return false }
        return entry.audioHash == FileHashing.sha256(data: Data(bytes.utf8)) && entry.timingsAreCurrent
            && (try? Data(contentsOf: file)) == Data(bytes.utf8)
    }

    func edit(_ body: String, deletingRecording: Bool = false) throws {
        try AudioLibrary.changeText(of: entry, to: body, deletingRecording: deletingRecording)
        entry.markAsUpdated()
        try context.save()
    }

    var hasFile: Bool { entry.audioFileURL != nil && AudioLibrary.existingFile(for: entry) != nil }

    /// Takes the other device's entry and what it sends. `only` limits the resources that arrive.
    func sync(from other: Device, only kinds: Set<String> = ["body", "tokens", "audio"]) throws {
        let peer = UUID()
        let built = try #require(SyncManifest.build(from: other.context))
        let manifest = try JSONDecoder().decode(SyncManifest.self, from: JSONEncoder().encode(built))
        try SyncEngine.merge(published: manifest, by: peer, context: context)
        var resources = [("body", Data(other.entry.body.utf8)), ("tokens", other.entry.tokens ?? Data())]
        if let file = AudioLibrary.existingFile(for: other.entry) {
            resources.append(("audio", try Data(contentsOf: file)))
        }
        for (kind, data) in resources where kinds.contains(kind) {
            if kind == "audio" { try SyncEngine.awaitMissingAudio(in: manifest, from: peer, context: context) }
            let url = URL.temporaryDirectory.appending(path: UUID().uuidString)
            try data.write(to: url)
            SyncEngine.handleReceivedResource(
                name: "\(kind):\(other.entry.id.uuidString)", at: url, from: peer, context: context)
        }
        SyncEngine.discardAllPending()
    }

    func cleanUp() {
        SyncEngine.discardAllPending()
        for file in files { try? FileManager.default.removeItem(at: file) }
        if let entry, let url = entry.audioFileURL {
            try? FileManager.default.removeItem(at: AudioLibrary.file(of: url))
        }
    }
}

// MARK: - Installing

@MainActor
@Suite struct AudioInstallCheckTests {
    private enum Fault: CaseIterable { case none, empty, otherText, outsideTheText, notTimings }

    @Test(arguments: [0, 1, 2, 3, 4]) func audioIsInstalledOnlyWithTimingsOfItsText(index: Int) throws {
        let fault = Fault.allCases[index]
        let entry = Entry(title: "E", body: "alpha beta")
        entry.recordBodyIdentity()
        let staged = URL.temporaryDirectory.appending(path: "\(UUID().uuidString).m4a")
        let destination = URL.documentsDirectory.appending(path: "\(UUID().uuidString).m4a")
        try Data("A".utf8).write(to: staged)
        defer { [staged, destination].forEach { try? FileManager.default.removeItem(at: $0) } }
        let far = WordToken(word: "x", nsRange: NSRange(location: 50, length: 3), startTime: 0, endTime: 1)
        let tokens =
            switch fault {
            case .none, .otherText: try entry.evenTimings()
            case .empty: Data("[]".utf8)
            case .outsideTheText: try JSONEncoder().encode([far])
            case .notTimings: Data("?".utf8)
            }
        let identity = fault == .otherText ? TextIdentity(version: 1, hash: "other") : entry.textIdentity
        var updated = false
        func install() throws {
            try AudioLibrary.install(
                staged, as: destination, in: entry, tokens: tokens, timingsIdentity: identity, hash: "h"
            ) { _ in updated = true }
        }

        if fault == .none {
            try install()
            #expect(entry.timingsAreCurrent && updated)
        } else {
            #expect(throws: AudioLibrary.UnusableTimings.self) { try install() }
            #expect(!updated && entry.audioHash == nil && entry.audioFileURL == nil && entry.tokens == nil)
            #expect(FileManager.default.fileExists(atPath: staged.path))
            #expect(!FileManager.default.fileExists(atPath: destination.path))
        }
    }

    @Test(arguments: [false, true]) func speechThatCannotBeSavedLeavesTheOldAudio(sameAudio: Bool) throws {
        struct DiskFull: Error {}
        let context = ModelContext(
            try ModelContainer(
                for: Schema(LibrarySchema.models), configurations: ModelConfiguration(isStoredInMemoryOnly: true)))
        let entry = Entry(title: "E", body: "alpha beta")
        entry.recordBodyIdentity()
        context.insert(entry)
        func staged(_ audio: String) throws -> TTSService.StagedSpeech {
            let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let file = directory.appending(path: "speech.m4a")
            try Data(audio.utf8).write(to: file)
            return TTSService.StagedSpeech(
                entryID: entry.id, directory: directory, audioURL: file, tokens: try entry.evenTimings(),
                audioHash: FileHashing.sha256(data: Data(audio.utf8)), textIdentity: entry.textIdentity,
                voice: "af_heart", speed: 1, modelVersion: "r")
        }
        let service = TTSService.shared
        try service.install(try staged("old"), in: entry)
        let old = try #require(AudioLibrary.existingFile(for: entry))
        defer { try? FileManager.default.removeItem(at: old) }
        let hash = entry.audioHash
        let version = entry.version

        func audioFiles() throws -> [String] {
            try FileManager.default.contentsOfDirectory(atPath: URL.documentsDirectory.path)
                .filter { $0.contains(entry.id.uuidString) }
        }
        let next = try staged(sameAudio ? "old" : "new")
        defer { next.discard() }
        var saves = 0
        #expect(throws: DiskFull.self) {
            try service.install(next, in: entry) {
                saves += 1
                if saves == 2 { throw DiskFull() }
                try $0.save()
            }
        }

        #expect(entry.audioHash == hash && entry.version == version && entry.timingsAreCurrent)
        #expect(AudioLibrary.existingFile(for: entry) == old)
        #expect(try Data(contentsOf: old) == Data("old".utf8))
        #expect(try audioFiles() == [old.lastPathComponent])

        // Saved, the new audio replaces the old file, also when it is the same.
        try service.install(try staged(sameAudio ? "old" : "new"), in: entry)
        let new = try #require(AudioLibrary.existingFile(for: entry))
        defer { try? FileManager.default.removeItem(at: new) }
        #expect(!context.hasChanges && entry.audioHash == next.audioHash)
        #expect(try audioFiles() == [new.lastPathComponent] && new != old)
    }

    @Test func speechOfATextEditedMeanwhileIsNotInstalled() throws {
        let context = ModelContext(
            try ModelContainer(
                for: Schema(LibrarySchema.models), configurations: ModelConfiguration(isStoredInMemoryOnly: true)))
        let entry = Entry(title: "E", body: "alpha beta")
        entry.recordBodyIdentity()
        context.insert(entry)
        let staged = TTSService.StagedSpeech(
            entryID: entry.id, directory: URL.temporaryDirectory.appending(path: UUID().uuidString),
            audioURL: URL.temporaryDirectory.appending(path: "none.m4a"), tokens: try entry.evenTimings(),
            audioHash: "h", textIdentity: entry.textIdentity, voice: "af_heart", speed: 1, modelVersion: "r")
        try TTSService.requireUnchanged(entry, since: staged, audio: nil)

        // Audio that arrived meanwhile is not replaced either.
        entry.audioHash = "arrived"
        #expect(throws: TTSService.EntryChanged.self) {
            try TTSService.requireUnchanged(entry, since: staged, audio: nil)
        }
        entry.audioHash = nil
        entry.replaceBody("alpha beta gamma")
        #expect(throws: TTSService.EntryChanged.self) {
            try TTSService.requireUnchanged(entry, since: staged, audio: nil)
        }
    }

    /// Another device can have deleted it.
    @Test func speechOfAnEntryDeletedMeanwhileIsNotInstalled() throws {
        let context = ModelContext(
            try ModelContainer(
                for: Schema(LibrarySchema.models), configurations: ModelConfiguration(isStoredInMemoryOnly: true)))
        let entry = Entry(title: "E", body: "alpha beta")
        entry.recordBodyIdentity()
        context.insert(entry)
        try context.save()
        let staged = TTSService.StagedSpeech(
            entryID: entry.id, directory: URL.temporaryDirectory.appending(path: UUID().uuidString),
            audioURL: URL.temporaryDirectory.appending(path: "none.m4a"), tokens: try entry.evenTimings(),
            audioHash: "h", textIdentity: entry.textIdentity, voice: "af_heart", speed: 1, modelVersion: "r")
        try TTSService.requireUnchanged(entry, since: staged, audio: nil)
        context.delete(entry)
        try context.save()
        #expect(throws: TTSService.EntryChanged.self) {
            try TTSService.requireUnchanged(entry, since: staged, audio: nil)
        }
    }
}

// MARK: - Editing

@MainActor
@Suite struct TextEditAudioTests {
    @Test(arguments: [true, false]) func generatedAudioGoesWithTheTextItSpoke(hasFile: Bool) throws {
        let device = try Device()
        defer { device.cleanUp() }
        let entry = try device.addEntry(recording: false, hasFile: hasFile)
        let file = entry.audioFileURL

        try device.edit("alpha beta gamma delta")

        #expect(entry.audioHash == nil && entry.audioFileURL == nil && entry.tokens == nil && entry.fileSize == nil)
        #expect(entry.localAudioState == .none)
        #expect(entry.deletedRecordings.isEmpty)
        if let file { #expect(!FileManager.default.fileExists(atPath: file.path)) }
    }

    @Test func formattingAloneKeepsGeneratedAudio() throws {
        let device = try Device()
        defer { device.cleanUp() }
        let entry = try device.addEntry(recording: false)
        try device.edit("alpha **beta** gamma")
        #expect(device.hasFile && entry.timingsAreCurrent)
    }

    @Test(arguments: [true, false]) func aRecordingStaysWithTheWordsThatAreLeft(hasFile: Bool) throws {
        let device = try Device()
        defer { device.cleanUp() }
        let entry = try device.addEntry(recording: true, hasFile: hasFile)
        let hash = entry.audioHash

        try device.edit("alpha gamma")

        #expect(entry.audioHash == hash && device.hasFile == hasFile)
        #expect(entry.timingsAreCurrent && entry.words.map(\.word) == ["alpha", "gamma"])
    }

    @Test func aRecordingWithNoWordsLeftIsDeletedOnlyWithConsent() throws {
        let device = try Device()
        defer { device.cleanUp() }
        let entry = try device.addEntry(recording: true)
        let hash = entry.audioHash

        #expect(throws: AudioLibrary.RecordingWouldBeLost.self) { try device.edit("совсем другой текст") }
        #expect(entry.body == "alpha beta gamma" && device.hasFile && entry.timingsAreCurrent)

        try device.edit("совсем другой текст", deletingRecording: true)
        #expect(entry.body == "совсем другой текст")
        #expect(entry.audioHash == nil && entry.tokens == nil && !device.hasFile)
        #expect(entry.deletedRecordings == [hash])
    }
}

// MARK: - Sync

/// SyncEngine keeps its pending state in statics, so these run one at a time.
@MainActor
@Suite(.serialized) struct RecordingSyncTests {
    private func pair(
        recording: Bool = true, otherHasFile: Bool = false
    ) throws -> (owner: Device, other: Device) {
        let (owner, other) = (try Device(), try Device())
        try owner.addEntry(recording: recording)
        try other.addEntry(id: owner.entry.id, recording: recording, hasFile: otherHasFile)
        return (owner, other)
    }

    /// The device that edits has only the record of the recording; the other one has its only file.
    @Test func editingWhereTheFileIsMissingKeepsTheOnlyCopyElsewhere() throws {
        let (owner, other) = try pair()
        defer { [owner, other].forEach { $0.cleanUp() } }

        try other.edit("alpha gamma delta")
        let carried = other.entry.words.map(\.word)
        #expect(carried.first == "alpha" && !carried.contains("beta"))
        try owner.sync(from: other)

        #expect(owner.entry.body == "alpha gamma delta")
        #expect(owner.hasFile)
        // The timings the edit left, whichever words it could match.
        #expect(owner.entry.timingsAreCurrent && owner.entry.words.map(\.word) == carried)
    }

    /// The peer never knew the recording: its edit cannot mean to delete it.
    @Test func anEditFromAPeerThatNeverHadTheRecordingKeepsIt() throws {
        let (owner, other) = try pair()
        defer { [owner, other].forEach { $0.cleanUp() } }
        AudioLibrary.removeAudio(from: other.entry)
        try other.edit("alpha gamma delta")
        try other.edit("alpha gamma delta epsilon")

        try owner.sync(from: other)

        #expect(owner.entry.body == "alpha gamma delta epsilon")
        #expect(owner.hasFile && owner.entry.timingsAreCurrent)
        #expect(owner.entry.audioOrigin?.isUserFile == true && owner.entry.fileSize == 1)
        // The recording then reaches the peer.
        #expect(owner.entry.version > other.entry.version)
        try other.sync(from: owner)
        #expect(other.hasFile && other.entry.timingsAreCurrent)
    }

    @Test func anUnrelatedTextWithoutConsentLeavesBothAsTheyAre() throws {
        let (owner, other) = try pair()
        defer { [owner, other].forEach { $0.cleanUp() } }
        AudioLibrary.removeAudio(from: other.entry)
        try other.edit("nothing alike")
        try other.edit("nothing alike here")

        try owner.sync(from: other)

        #expect(owner.entry.body == "alpha beta gamma")
        #expect(owner.hasFile && owner.entry.timingsAreCurrent)
        #expect(other.entry.body == "nothing alike here")
    }

    @Test func aRecordingDeletedWithConsentIsDeletedOnTheOtherDevice() throws {
        let (owner, other) = try pair()
        defer { [owner, other].forEach { $0.cleanUp() } }
        let file = try #require(owner.entry.audioFileURL)

        try other.edit("nothing alike", deletingRecording: true)
        // Later edits still carry the consent.
        try other.edit("nothing alike here")
        try owner.sync(from: other)

        #expect(owner.entry.body == "nothing alike here")
        #expect(owner.entry.audioHash == nil && owner.entry.tokens == nil)
        #expect(!FileManager.default.fileExists(atPath: file.path))
    }

    @Test func generatedAudioIsDroppedWithThePeersEdit() throws {
        let (owner, other) = try pair(recording: false)
        defer { [owner, other].forEach { $0.cleanUp() } }
        try other.edit("alpha gamma")
        try owner.sync(from: other)
        #expect(owner.entry.body == "alpha gamma")
        #expect(owner.entry.audioHash == nil && !owner.hasFile)
    }

    // MARK: Other audio in place of the recording

    /// A peer that never knew the recording edits the text and generates speech of it.
    @Test(arguments: ["alpha gamma delta", "alpha beta gamma"])
    func speechFromAPeerThatNeverHadTheRecordingDoesNotReplaceIt(text: String) throws {
        let (owner, other) = (try Device(), try Device())
        defer { [owner, other].forEach { $0.cleanUp() } }
        try owner.addEntry(recording: true)
        try other.addText(text, id: owner.entry.id)
        try other.replaceAudio(with: "speech", recording: false)

        try owner.sync(from: other)

        #expect(owner.entry.body == text)
        #expect(owner.holds("A") && owner.entry.hasRecording)
        // The recording then takes the place of the speech, which can be made again.
        try other.sync(from: owner)
        #expect(other.holds("A") && other.entry.hasRecording)
    }

    @Test(arguments: [("nothing alike", false), ("alpha gamma", true)])
    func audioThatCannotGiveWayLeavesBothDevicesAsTheyAre(text: String, recording: Bool) throws {
        let (owner, other) = (try Device(), try Device())
        defer { [owner, other].forEach { $0.cleanUp() } }
        try owner.addEntry(recording: true)
        try other.addText(text, id: owner.entry.id)
        try other.replaceAudio(with: "B", recording: recording)

        try owner.sync(from: other)

        #expect(owner.entry.body == "alpha beta gamma" && owner.holds("A"))
        #expect(other.entry.body == text && other.holds("B"))
    }

    /// The user replaced the recording on a device that knew it, more than once before the sync.
    @Test(arguments: [1, 2]) func aRecordingTheUserReplacedIsReplacedOnTheOtherDevice(times: Int) throws {
        let (owner, other) = try pair(otherHasFile: true)
        defer { [owner, other].forEach { $0.cleanUp() } }
        if times == 2 { try other.replaceAudio(with: "B", recording: true) }
        try other.replaceAudio(with: "speech", recording: false)

        try owner.sync(from: other)

        #expect(owner.holds("speech") && !owner.entry.hasRecording)
    }

    /// A freed chapter that then got a peer's recording knows it without the file. Other audio with the same timings needs
    /// no transfer, and is judged all the same.
    @Test(arguments: [true, false]) func aFreedRecordingIsNotReplacedByAnUpdateThatNeedsNoFiles(recording: Bool) throws
    {
        let (owner, other) = (try Device(), try Device())
        defer { [owner, other].forEach { $0.cleanUp() } }
        let entry = try owner.addEntry(recording: true, hasFile: false)
        entry.localAudioState = .evicted
        let hash = entry.audioHash
        try other.addText(entry.body, id: entry.id)
        try other.replaceAudio(with: "B", recording: recording)
        other.entry.title = "Renamed"
        try other.context.save()
        #expect(other.entry.tokensHash == entry.tokensHash)

        try owner.sync(from: other, only: [])

        #expect(entry.audioHash == hash && entry.hasRecording && entry.timingsAreCurrent)
        #expect(entry.localAudioState == .evicted)
        // Speech gives way and the rest of the update applies; another recording leaves both as they are.
        #expect(entry.title == (recording ? "Entry" : "Renamed"))
        #expect((entry.version > other.entry.version) == !recording)
    }

    /// Bulk updates of a large book must not project every chapter.
    @Test func theTextIsProjectedOnlyWhenARecordingsTimingsHaveToMove() throws {
        let device = try Device()
        defer { device.cleanUp() }
        let entry = try device.addEntry(recording: true)
        let hash = try #require(entry.audioHash)
        var projected = 0
        func text() -> TextProjection {
            projected += 1
            return entry.projection
        }
        func ask(audioHash: String?, recording: Bool = false, deleted: [String] = []) {
            _ = AudioLibrary.fateOfRecording(
                of: entry, text: text(), audioHash: audioHash, audioIsRecording: recording, deleted: deleted)
        }
        ask(audioHash: hash)
        ask(audioHash: "B", recording: true)
        ask(audioHash: "B", deleted: [hash])
        #expect(projected == 0)
        ask(audioHash: "B")
        #expect(projected == 1)

        AudioLibrary.removeAudio(from: entry)
        ask(audioHash: nil)
        ask(audioHash: "B")
        #expect(projected == 1)
    }

    /// The consent was for the recording as it was then, not for the same file added again later.
    @Test func anOldConsentDoesNotDeleteARecordingAddedAgain() throws {
        let (owner, other) = try pair(otherHasFile: true)
        defer { [owner, other].forEach { $0.cleanUp() } }
        try owner.edit("nothing alike", deletingRecording: true)
        try other.sync(from: owner)
        #expect(other.entry.audioHash == nil)
        try owner.replaceAudio(with: "A", recording: true)
        // The peer has not heard of it and edits its text.
        for text in ["nothing alike now", "nothing alike today", "nothing alike at last"] { try other.edit(text) }

        try owner.sync(from: other)

        #expect(owner.entry.body == "nothing alike at last" && owner.holds("A"))
    }

    /// The connection breaks before the text comes: the timings still belong to the text that is here.
    @Test func timingsStayWithTheirTextUntilTheNewTextArrives() throws {
        let (owner, other) = try pair(otherHasFile: true)
        defer { [owner, other].forEach { $0.cleanUp() } }
        // Appended text keeps every timing, so only their name changes.
        try other.edit("alpha beta gamma delta")
        // The same bytes: JSON does not order its keys.
        owner.entry.setTimings(other.entry.tokens, for: owner.entry.projection)
        try owner.context.save()

        try owner.sync(from: other, only: [])
        #expect(owner.entry.body == "alpha beta gamma" && owner.entry.timingsAreCurrent)

        try owner.sync(from: other)
        #expect(owner.entry.body == "alpha beta gamma delta" && owner.entry.timingsAreCurrent)
    }

    /// The peer's record promises audio, and other bytes or timings come.
    @Test(arguments: ["file", "timings"]) func audioThatDoesNotFitItsRecordIsNotTaken(fault: String) throws {
        let (owner, other) = try pair(recording: false, otherHasFile: true)
        defer { [owner, other].forEach { $0.cleanUp() } }
        try AudioLibrary.installTimed(
            {
                let url = URL.temporaryDirectory.appending(path: UUID().uuidString)
                try Data("B".utf8).write(to: url)
                return url
            }(), as: .documentsDirectory.appending(path: "\(UUID().uuidString).m4a"), in: other.entry, duration: 2,
            hash: FileHashing.sha256(data: Data((fault == "file" ? "C" : "B").utf8)))
        if fault == "timings" { other.entry.tokensTextHash = "another text" }
        other.entry.markAsUpdated()
        try other.context.save()

        try owner.sync(from: other)

        #expect(owner.entry.audioHash == FileHashing.sha256(data: Data("A".utf8)))
        #expect(owner.hasFile && owner.entry.timingsAreCurrent)
        #expect(owner.entry.version < other.entry.version)
    }
}

// MARK: - Backup

@MainActor
@Suite struct RecordingBackupTests {
    /// A backup of the entry as text only, newer than the device's copy.
    private func restoreText(_ body: String, over device: Device) async throws {
        let source = try Device()
        let archived = Entry(
            id: device.entry.id, title: "Archived", body: body, updatedAt: .now.addingTimeInterval(3600))
        source.context.insert(archived)
        try source.context.save()
        let archive = try await BackupManager.shared.createBackup(modelContext: source.context)
        defer { try? FileManager.default.removeItem(at: archive) }
        try await BackupManager.shared.restoreBackup(from: archive, modelContext: device.context)
    }

    @Test func aRestoredTextTakesTheRecordingWithIt() async throws {
        let device = try Device()
        defer { device.cleanUp() }
        let entry = try device.addEntry(recording: true)
        try await restoreText("alpha gamma", over: device)
        #expect(entry.body == "alpha gamma" && entry.title == "Archived")
        #expect(device.hasFile && entry.timingsAreCurrent)
    }

    @Test func aRestoredTextDropsAudioGeneratedFromAnotherOne() async throws {
        let device = try Device()
        defer { device.cleanUp() }
        let entry = try device.addEntry(recording: false)
        try await restoreText("alpha gamma", over: device)
        #expect(entry.body == "alpha gamma" && entry.audioHash == nil && entry.tokens == nil)
    }

    @Test func aRestoreNeverCostsARecording() async throws {
        let device = try Device()
        defer { device.cleanUp() }
        let entry = try device.addEntry(recording: true)
        try await restoreText("nothing alike", over: device)
        #expect(entry.body == "alpha beta gamma")
        #expect(device.hasFile && entry.timingsAreCurrent)
    }

    private func restore(_ source: Device, over device: Device) async throws {
        source.entry.updatedAt = .now.addingTimeInterval(3600)
        try source.context.save()
        let archive = try await BackupManager.shared.createBackup(modelContext: source.context)
        defer { try? FileManager.default.removeItem(at: archive) }
        try await BackupManager.shared.restoreBackup(from: archive, modelContext: device.context)
    }

    @Test(arguments: [
        ("alpha gamma", false, "alpha gamma"), ("nothing alike", false, "alpha beta gamma"),
        ("alpha gamma", true, "alpha beta gamma"),
    ])
    func otherAudioInABackupDoesNotReplaceARecording(text: String, recording: Bool, result: String) async throws {
        let (device, source) = (try Device(), try Device())
        defer { [device, source].forEach { $0.cleanUp() } }
        let entry = try device.addEntry(recording: true)
        try source.addText(text, id: entry.id)
        // Bytes of its own: the cases run at the same time.
        let bytes = UUID().uuidString
        try source.replaceAudio(with: bytes, recording: recording)

        try await restore(source, over: device)

        #expect(entry.body == result)
        #expect(device.holds("A") && entry.hasRecording)
        // The backup's audio that was not taken leaves no file behind.
        for _ in 0..<100 where try await copies(of: bytes) > 1 { try await Task.sleep(for: .milliseconds(50)) }
        #expect(try await copies(of: bytes) == 1)
    }

    /// The files in Documents that hold `text`. Off the main actor, which every other test needs, and by size first: the
    /// folder holds the audio of all of them.
    @concurrent
    private nonisolated func copies(of text: String) async throws -> Int {
        try FileManager.default.contentsOfDirectory(
            at: .documentsDirectory, includingPropertiesForKeys: [.fileSizeKey]
        )
        .count {
            (try? $0.resourceValues(forKeys: [.fileSizeKey]))?.fileSize == text.utf8.count
                && (try? Data(contentsOf: $0)) == Data(text.utf8)
        }
    }

    /// The backup knows that the user deleted the recording, and has no audio in its place.
    @Test(arguments: [true, false]) func aDeletedRecordingsFileGoesOnlyOnceTheRestoreIsSaved(saves: Bool) async throws {
        let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        func context(allowsSave: Bool) throws -> ModelContext {
            ModelContext(
                try ModelContainer(
                    for: Folder.self, Entry.self, Tombstone.self, Note.self,
                    configurations: ModelConfiguration(
                        url: directory.appending(path: "store"), allowsSave: allowsSave)))
        }
        let source = try Device()
        defer { source.cleanUp() }
        let archived = try source.addEntry(recording: true)
        let id = archived.id
        let file = URL.documentsDirectory.appending(path: "\(UUID().uuidString).m4a")
        try Data("A".utf8).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        do {
            let library = try context(allowsSave: true)
            let entry = Entry(id: id, title: "Entry", body: archived.body, updatedAt: .distantPast)
            entry.audioFileURL = file
            try entry.timeAudio(hash: try #require(archived.audioHash))
            entry.audioOrigin = .userFile(name: "a.mp3")
            library.insert(entry)
            try library.save()
        }
        try source.edit("nothing alike", deletingRecording: true)
        let archive = try await BackupManager.shared.createBackup(modelContext: source.context)
        defer { try? FileManager.default.removeItem(at: archive) }

        let target = try context(allowsSave: saves)
        if saves {
            try await BackupManager.shared.restoreBackup(from: archive, modelContext: target)
            #expect(try target.fetch(FetchDescriptor<Entry>()).first?.audioHash == nil)
            for _ in 0..<100 where FileManager.default.fileExists(atPath: file.path) {
                try await Task.sleep(for: .milliseconds(10))
            }
        } else {
            await #expect(throws: (any Error).self) {
                try await BackupManager.shared.restoreBackup(from: archive, modelContext: target)
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        #expect(FileManager.default.fileExists(atPath: file.path) == !saves)
    }

    @Test func aBackupMadeAfterTheUserReplacedTheRecordingReplacesIt() async throws {
        let (device, source) = (try Device(), try Device())
        defer { [device, source].forEach { $0.cleanUp() } }
        let entry = try device.addEntry(recording: true)
        try source.addEntry(id: entry.id, recording: true)
        try source.replaceAudio(with: "speech", recording: false)
        try await restore(source, over: device)
        #expect(device.holds("speech"))
    }

    @Test func aBackupWhoseAudioHasNoTimingsIsRefusedWhole() async throws {
        let source = try Device()
        defer { source.cleanUp() }
        try source.addEntry(recording: true).tokens = nil
        let archive = try await BackupManager.shared.createBackup(modelContext: source.context)
        defer { try? FileManager.default.removeItem(at: archive) }
        let target = try Device()
        await #expect(throws: (any Error).self) {
            try await BackupManager.shared.restoreBackup(from: archive, modelContext: target.context)
        }
        #expect(try target.context.fetch(FetchDescriptor<Entry>()).isEmpty)
    }
}

// MARK: - ZIP

@MainActor
@Suite struct ChapterArchiveTests {
    /// Writes an archive of a recorded entry and lets `change` damage it before it is read.
    private func roundTrip(change: (URL) throws -> Void = { _ in }) throws -> (Device, Folder, Result<Entry, any Error>)
    {
        let device = try Device()
        try device.addEntry(recording: true)
        let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try ChapterArchive.write(device.entry, named: "Entry", to: directory)
        try change(directory)
        let folder = Folder(name: "F")
        device.context.insert(folder)
        return (
            device, folder,
            Result {
                try ChapterArchive.add(
                    ChapterArchive.read(from: directory), to: folder, context: device.context)
            }
        )
    }

    @Test func anExportedChapterComesBackWithItsTimings() throws {
        let (device, folder, result) = try roundTrip()
        let entry = try result.get()
        defer {
            AudioLibrary.removeAudio(from: entry)
            device.cleanUp()
        }
        #expect(entry.folder === folder && entry.body == device.entry.body && entry.id != device.entry.id)
        #expect(entry.audioHash == device.entry.audioHash && entry.timingsAreCurrent)
        #expect(AudioLibrary.existingFile(for: entry) != nil)
        #expect(entry.hasRecording)
    }

    @Test(arguments: ["Entry_tokens.json", "Entry.txt", "Entry.m4a"])
    func anArchiveWhoseAudioDoesNotFitAddsNothing(changed: String) throws {
        let (device, folder, result) = try roundTrip {
            try Data((changed.hasSuffix("json") ? "[]" : "something else").utf8).write(to: $0.appending(path: changed))
        }
        defer { device.cleanUp() }
        #expect(throws: ChapterArchive.Failure.self) { try result.get() }
        #expect(folder.entries.isEmpty)
        #expect(try device.context.fetch(FetchDescriptor<Entry>()).count == 1)
    }

    /// Adds a recorded entry from a ZIP to a folder of its library, with `meanwhile` run once the archive is checked.
    private func addFromZIP(meanwhile: (Device, Folder) throws -> Void) async throws -> (
        device: Device, folderID: UUID, result: Result<Void, any Error>
    ) {
        let device = try Device()
        try device.addEntry(recording: true)
        let folder = Folder(name: "F")
        device.context.insert(folder)
        try device.context.save()
        let fm = FileManager.default
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let files = root.appending(path: "Entry")
        try fm.createDirectory(at: files, withIntermediateDirectories: true)
        try ChapterArchive.write(device.entry, named: "Entry", to: files)
        let archive = root.appending(path: "Entry.zip")
        try fm.zipItem(at: files, to: archive)
        let id = folder.id
        var unpacked: URL?
        let result: Result<Void, any Error>
        do {
            try await ChapterArchive.add(archive, toFolder: id, context: device.context) {
                unpacked = $1
                let contents = try await ChapterArchive.unpack($0, into: $1)
                try meanwhile(device, folder)
                return contents
            }
            result = .success(())
        } catch {
            result = .failure(error)
        }
        let directory = try #require(unpacked)
        #expect(!fm.fileExists(atPath: directory.path))
        return (device, id, result)
    }

    @Test func aChapterIsAddedFromItsZIP() async throws {
        let (device, folderID, result) = try await addFromZIP { _, _ in }
        defer { device.cleanUp() }
        try result.get()
        let entries = try device.context.fetch(FetchDescriptor<Entry>())
        let added = try #require(entries.first { $0.folder?.id == folderID })
        defer { AudioLibrary.removeAudio(from: added) }
        #expect(entries.count == 2 && added.body == device.entry.body)
        #expect(AudioLibrary.existingFile(for: added) != nil && added.timingsAreCurrent)
    }

    @Test func aFolderDeletedWhileItsArchiveIsPreparedGetsNothing() async throws {
        let (device, _, result) = try await addFromZIP { try DeletionService.delete($1, in: $0.context) }
        defer { device.cleanUp() }
        #expect(throws: ChapterArchive.Failure.self) { try result.get() }
        #expect(try device.context.fetch(FetchDescriptor<Folder>()).isEmpty)
        #expect(try device.context.fetch(FetchDescriptor<Entry>()).map(\.id) == [device.entry.id])
    }

    @Test func anImportCancelledWhileItsArchiveIsPreparedAddsNothing() async throws {
        let task = Task {
            try await addFromZIP { _, _ in withUnsafeCurrentTask { $0?.cancel() } }
        }
        let (device, _, result) = try await task.value
        defer { device.cleanUp() }
        #expect(throws: CancellationError.self) { try result.get() }
        #expect(try device.context.fetch(FetchDescriptor<Entry>()).map(\.id) == [device.entry.id])
    }

    /// Timings of other audio can fit the text in every range and still be wrong.
    @Test func anArchiveWithForeignTimingsThatFitTheTextAddsNothing() throws {
        let (device, folder, result) = try roundTrip {
            let foreign = BookLibrary.evenWords(of: "alpha beta gamma", duration: 30)
            try JSONEncoder().encode(foreign).write(to: $0.appending(path: "Entry_tokens.json"))
        }
        defer { device.cleanUp() }
        #expect(throws: ChapterArchive.Failure.self) { try result.get() }
        #expect(folder.entries.isEmpty)
    }

    /// A chapter's text is plain: what looks like Markdown in it is text, and stays so in the entry it becomes.
    @Test(arguments: [
        "5*3*2 and __init__ or snake_case_name", #"C:\new\*dir, a \ b"#, "AT&amp;T &copy; & Co",
        "<b>tag</b> <http://a.example>",
        "[label](http://a.example) ![alt](b.png) ^[one](inflect: true)", "`code` ``more``", "~~gone~~ ~x~",
        "*Привіт*, **світе** 👩🏽‍💻", "Two  \nlines\\\nand\n\n    more",
        "5*3*2 at http://a.example/b_c_d?x=1&y=2, www.b.example/c_d and e_f@g.example", "Nothing special.",
    ])
    func aBookChaptersTextSurvivesAnArchive(text: String) throws {
        let device = try Device()
        defer { device.cleanUp() }
        let document = ChapterDocument(blocks: [Block(content: .paragraph(inlines: [.text(TextRun(text))]))])
        let entry = Entry(title: "Chapter", body: "")
        entry.contentKind = .document
        let data = try DocumentCodec.encode(document)
        entry.setDocument(data)
        entry.documentHash = FileHashing.sha256(data: data)
        let identity = try document.projection().identity
        (entry.projectionVersion, entry.renderedTextHash) = (identity.version, identity.hash)
        device.context.insert(entry)
        #expect(entry.projection.text == text)
        let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try ChapterArchive.write(entry, named: "Entry", to: directory)
        // The text file is for reading elsewhere too.
        #expect(try String(contentsOf: directory.appending(path: "Entry.txt"), encoding: .utf8) == text)
        let folder = Folder(name: "F")
        device.context.insert(folder)
        let added = try ChapterArchive.add(
            ChapterArchive.read(from: directory), to: folder, context: device.context)
        #expect(added.projection.text == text)
    }

    @Test func anArchiveOfTextAloneIsAdded() throws {
        let device = try Device()
        defer { device.cleanUp() }
        let entry = try device.addEntry(recording: false)
        AudioLibrary.removeAudio(from: entry)
        let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try ChapterArchive.write(entry, named: "Entry", to: directory)
        let folder = Folder(name: "F")
        device.context.insert(folder)
        let added = try ChapterArchive.add(
            ChapterArchive.read(from: directory), to: folder, context: device.context)
        #expect(added.body == entry.body && added.audioHash == nil)
    }
}

@Test func aTitleOfAnyLengthNamesAFile() throws {
    #expect(ChapterExport.fileName(for: "Chapter 1: Начало") == "Chapter_1__Начало")
    #expect(ChapterExport.fileName(for: "") == "Chapter")
    for title in [
        String(repeating: "word ", count: 60), String(repeating: "глава ", count: 60),
        String(repeating: "章", count: 300),
    ] {
        let file = URL.temporaryDirectory.appending(path: ChapterExport.fileName(for: title) + "_tokens.json")
        try Data().write(to: file)
        try FileManager.default.removeItem(at: file)
    }
}
