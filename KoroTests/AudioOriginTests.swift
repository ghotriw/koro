import Foundation
import SwiftData
import Testing

@testable import Koro

/// Phase 4a, step 1: the book's speech settings, the chapter's source, what its audio was made with, and the
/// local state. See docs/books-speech.md.
@MainActor
@Suite struct AudioOriginTests {
    private let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    private let early = Date(timeIntervalSince1970: 1_000)
    private let late = Date(timeIntervalSince1970: 2_000)

    private func inMemoryContainer() throws -> ModelContainer {
        try ModelContainer(
            for: Schema(LibrarySchema.models), configurations: ModelConfiguration(isStoredInMemoryOnly: true))
    }

    private func staged(_ text: String) throws -> URL {
        let url = URL.temporaryDirectory.appending(path: "\(UUID().uuidString).m4a")
        try Data(text.utf8).write(to: url)
        return url
    }

    // MARK: Settings and source merge by date

    @Test func newerSpeechSettingsWinWhole() {
        let folder = Folder(name: "Book")
        folder.setSpeechSettings(voice: "af_heart", speed: 1.0, now: early)
        folder.mergeSpeechSettings(BookSpeechSettings(voice: "bf_emma", speed: 1.2, updatedAt: late))
        #expect(folder.speechSettings == BookSpeechSettings(voice: "bf_emma", speed: 1.2, updatedAt: late))

        // An older copy changes nothing, and neither does the same date with the same value.
        #expect(!folder.mergeSpeechSettings(BookSpeechSettings(voice: "af_heart", speed: 1.0, updatedAt: early)))
        #expect(!folder.mergeSpeechSettings(folder.speechSettings))
        #expect(folder.speechVoice == "bf_emma")
    }

    @Test func speechSettingsDatedEquallyEndWithOneValueOnBothDevices() {
        let a = BookSpeechSettings(voice: "af_heart", speed: 1.0, updatedAt: late)
        let b = BookSpeechSettings(voice: "bf_emma", speed: 1.0, updatedAt: late)
        let one = Folder(name: "Book")
        let other = Folder(name: "Book")
        one.mergeSpeechSettings(a)
        other.mergeSpeechSettings(b)
        one.mergeSpeechSettings(other.speechSettings)
        other.mergeSpeechSettings(one.speechSettings)
        #expect(one.speechSettings == other.speechSettings)
    }

    @Test func settingTheSameSpeechAgainKeepsItsDate() {
        let folder = Folder(name: "Book")
        folder.setSpeechSettings(voice: "af_heart", speed: 1.0, now: early)
        folder.setSpeechSettings(voice: "af_heart", speed: 1.0, now: late)
        #expect(folder.speechUpdatedAt == early)
        // A clock behind the stored date still wins over it.
        folder.setSpeechSettings(voice: "af_heart", speed: 1.5, now: early.addingTimeInterval(-500))
        #expect(folder.speechSettings.map { $0.updatedAt > early } == true)
    }

    @Test func aCollectionHasNoSpeechSettings() {
        #expect(Folder(name: "Podcasts").speechSettings == nil)
    }

    @Test func newerAudioSourceWins() {
        let entry = Entry(title: "Chapter", body: "")
        #expect(entry.audioSource == .book)
        entry.mergeAudioSource(.userFile, updatedAt: late)
        entry.mergeAudioSource(.book, updatedAt: early)
        #expect(entry.audioSource == .userFile)
        entry.mergeAudioSource(.book, updatedAt: nil)
        #expect(entry.audioSource == .userFile)
        entry.setAudioSource(.book, now: early)
        #expect(entry.audioSource == .book)
        #expect(entry.audioSourceUpdatedAt.map { $0 > late } == true)
    }

    // MARK: Settings at import

    @Test func importTakesTheLastSelectedVoiceAndSpeed() throws {
        let defaults = try #require(UserDefaults(suiteName: UUID().uuidString))
        #expect(BookSpeechSettings.lastSelected(defaults: defaults, now: early).voice == "phonon:Teddy")
        BookSpeechSettings.select(voice: "phonon:aria", speed: 1.25, defaults: defaults)
        let settings = BookSpeechSettings.lastSelected(defaults: defaults, now: early)
        #expect(settings == BookSpeechSettings(voice: "phonon:aria", speed: 1.25, updatedAt: early))
    }

    // MARK: Origin arrives with the audio

    @Test func installedAudioCarriesItsOriginAndIsAvailable() throws {
        let entry = Entry(title: "Chapter", body: "text")
        let destination = documents.appending(path: "\(UUID().uuidString).m4a")
        defer { try? FileManager.default.removeItem(at: destination) }
        let origin = SpeechInput.origin(
            textIdentity: entry.textIdentity, voice: "af_heart", speed: 1, modelVersion: "rev1")

        try AudioLibrary.installTimed(staged("a"), as: destination, in: entry, hash: "h") {
            $0.audioOrigin = origin
        }
        #expect(entry.audioOrigin == origin)
        #expect(entry.localAudioState == .available)
        #expect(!entry.hasRecording)

        AudioLibrary.removeAudio(from: entry)
        #expect(entry.audioOrigin == nil)
        #expect(entry.localAudioState == .none)
    }

    @Test func audioFromAUserFileIsKeptOnEdit() throws {
        let entry = Entry(title: "Chapter", body: "text")
        let destination = documents.appending(path: "\(UUID().uuidString).m4a")
        defer { try? FileManager.default.removeItem(at: destination) }
        try AudioLibrary.installTimed(staged("a"), as: destination, in: entry, hash: "h") {
            $0.audioOrigin = .userFile(name: "chapter one.mp3")
        }
        #expect(entry.hasRecording)
    }

    @Test func aGeneratedMarkdownEntryGetsAnOriginFromItsProjection() {
        let entry = Entry(title: "Note", body: "# Title\n\nSome **bold** text.")
        let origin = SpeechInput.origin(
            textIdentity: entry.textIdentity, voice: "af_heart", speed: 1, modelVersion: "rev1")
        let generated = origin.generated
        #expect(generated?.speechInputHash.count == 64)
        #expect(generated?.voice == "af_heart")
        #expect(generated?.modelVersion == "rev1")
    }

    @Test func originSurvivesTheManifestAndTheBackupJSON() throws {
        let origins: [AudioOrigin] = [
            SpeechInput.origin(
                textIdentity: TextIdentity(version: 1, hash: "t"), voice: "af_heart", speed: 1.1, modelVersion: "r"),
            .userFile(name: "Глава 1.mp3"),
        ]
        for origin in origins {
            #expect(AudioOrigin(jsonObject: origin.jsonObject) == origin)
            let data = try JSONEncoder().encode(origin)
            #expect(try JSONDecoder().decode(AudioOrigin.self, from: data) == origin)
        }
        #expect(AudioOrigin(jsonObject: nil) == nil)
        #expect(AudioOrigin(jsonObject: ["unknown": 1]) == nil)
    }

    // MARK: Outdated is decided by the hash

    @Test func speechInputHashFollowsEveryInput() {
        let text = TextIdentity(version: 1, hash: "t")
        let base = SpeechInput.hash(textIdentity: text, voice: "af_heart", speed: 1, modelVersion: "r")
        #expect(base == SpeechInput.hash(textIdentity: text, voice: "af_heart", speed: 1, modelVersion: "r"))
        #expect(
            base
                != SpeechInput.hash(
                    textIdentity: TextIdentity(version: 2, hash: "t"), voice: "af_heart", speed: 1, modelVersion: "r"))
        #expect(
            base
                != SpeechInput.hash(
                    textIdentity: TextIdentity(version: 1, hash: "u"), voice: "af_heart", speed: 1, modelVersion: "r"))
        #expect(base != SpeechInput.hash(textIdentity: text, voice: "bf_emma", speed: 1, modelVersion: "r"))
        #expect(base != SpeechInput.hash(textIdentity: text, voice: "af_heart", speed: 1.5, modelVersion: "r"))
        #expect(base != SpeechInput.hash(textIdentity: text, voice: "af_heart", speed: 1, modelVersion: "s"))
    }

    @Test func audioIsOutdatedOnlyWhenTheHashOfTheSettingsNowDiffers() {
        let entry = Entry(title: "Chapter", body: "Some text.")
        let settings = BookSpeechSettings(voice: "af_heart", speed: 1, updatedAt: early)
        let version: (SpeechEngineKind) -> String = { _ in "r" }
        #expect(!entry.hasOutdatedAudio(settings: settings, modelVersion: version))  // no audio

        entry.audioHash = "h"
        entry.audioOrigin = SpeechInput.origin(
            textIdentity: entry.textIdentity, voice: "af_heart", speed: 1, modelVersion: "r")
        #expect(!entry.hasOutdatedAudio(settings: settings, modelVersion: version))

        let faster = BookSpeechSettings(voice: "af_heart", speed: 1.5, updatedAt: late)
        #expect(entry.hasOutdatedAudio(settings: faster, modelVersion: version))
        #expect(entry.hasOutdatedAudio(settings: settings, modelVersion: { _ in "r2" }))
        #expect(!entry.hasOutdatedAudio(settings: nil, modelVersion: version))

        entry.audioOrigin = .userFile(name: "file.mp3")
        #expect(!entry.hasOutdatedAudio(settings: faster, modelVersion: version))
    }

    /// The generator takes a `Float`; the book's settings hold the exact `Double`.
    @Test(arguments: [1.05, 1.1, 0.95, 1.15, 1.35, 0.85])
    func audioGeneratedAtAFloatSpeedIsNotOutdated(speed: Double) {
        let entry = Entry(title: "Chapter", body: "Some text.")
        entry.audioHash = "h"
        entry.audioOrigin = SpeechInput.origin(
            textIdentity: entry.textIdentity, voice: "af_heart", speed: Double(Float(speed)), modelVersion: "r")
        let settings = BookSpeechSettings(voice: "af_heart", speed: speed, updatedAt: early)
        #expect(entry.audioOrigin?.generated?.speed == speed)
        #expect(!entry.hasOutdatedAudio(settings: settings, modelVersion: { _ in "r" }))
    }

    @Test func changedTextOutdatesGeneratedAudio() {
        let entry = Entry(title: "Note", body: "First text.")
        entry.audioHash = "h"
        entry.audioOrigin = SpeechInput.origin(
            textIdentity: entry.textIdentity, voice: "af_heart", speed: 1, modelVersion: "r")
        entry.replaceBody("Another text.")
        let settings = BookSpeechSettings(voice: "af_heart", speed: 1, updatedAt: early)
        #expect(entry.hasOutdatedAudio(settings: settings, modelVersion: { _ in "r" }))
    }

    // MARK: Sync and backup

    @Test func syncManifestCarriesSettingsOriginAndSource() throws {
        let context = try ModelContext(inMemoryContainer())
        let folder = Folder(name: "Book")
        folder.kind = .book
        folder.setSpeechSettings(voice: "bf_emma", speed: 1.2, now: late)
        let entry = Entry(title: "Chapter", body: "text", folder: folder)
        entry.audioHash = "h"
        entry.audioOrigin = .userFile(name: "a.mp3")
        entry.setAudioSource(.userFile, now: late)
        entry.localAudioState = .evicted
        context.insert(folder)
        context.insert(entry)
        try context.save()

        let manifest = try #require(SyncManifest.build(from: context))
        let data = try JSONEncoder().encode(manifest)
        let decoded = try JSONDecoder().decode(SyncManifest.self, from: data)
        #expect(decoded.folders.first?.speechSettings == folder.speechSettings)
        let record = try #require(decoded.entries.first)
        #expect(record.audioOrigin == AudioOrigin.userFile(name: "a.mp3"))
        #expect(record.audioSource == AudioSource.userFile)
        #expect(record.audioSourceUpdatedAt == entry.audioSourceUpdatedAt)
        // The local state is never in the record.
        #expect(!String(decoding: data, as: UTF8.self).contains("localAudioState"))
    }

    @Test func backupRoundTripKeepsSettingsOriginAndSource() async throws {
        let fm = FileManager.default
        let audio = documents.appending(path: "\(UUID().uuidString).m4a")
        try Data("audio".utf8).write(to: audio)
        defer { try? fm.removeItem(at: audio) }

        let source = try ModelContext(inMemoryContainer())
        let folder = Folder(name: "Book")
        folder.setSpeechSettings(voice: "bf_emma", speed: 1.2, now: late)
        let entry = Entry(title: "Chapter", body: "text", folder: folder)
        entry.audioFileURL = audio
        try entry.timeAudio(hash: FileHashing.sha256(url: audio))
        entry.audioOrigin = SpeechInput.origin(
            textIdentity: entry.textIdentity, voice: "bf_emma", speed: 1.2, modelVersion: "r")
        entry.setAudioSource(.userFile, now: late)
        source.insert(folder)
        source.insert(entry)
        try source.save()

        let archive = try await BackupManager.shared.createBackup(modelContext: source)
        defer { try? fm.removeItem(at: archive) }
        let restored = try ModelContext(inMemoryContainer())
        try await BackupManager.shared.restoreBackup(from: archive, modelContext: restored)

        let restoredEntry = try #require(try restored.fetch(FetchDescriptor<Entry>()).first)
        if let url = restoredEntry.audioFileURL { defer { try? fm.removeItem(at: url) } }
        #expect(restoredEntry.audioOrigin == entry.audioOrigin)
        #expect(restoredEntry.audioSource == AudioSource.userFile)
        #expect(restoredEntry.audioSourceUpdatedAt == entry.audioSourceUpdatedAt)
        #expect(restoredEntry.localAudioState == LocalAudioState.available)
        let restoredFolder = try #require(try restored.fetch(FetchDescriptor<Folder>()).first)
        #expect(restoredFolder.speechSettings == folder.speechSettings)
    }

    @Test func aChosenFileKeepsItsCopyInAFolderOfItsOwn() {
        let chosen = ChosenAudioFile(entryID: UUID(), originalName: "one.mp3", fileExtension: "mp3")
        let other = ChosenAudioFile(entryID: chosen.entryID, originalName: "one.mp3", fileExtension: "mp3")
        let directory = URL(filePath: "/tmp/jobs", directoryHint: .isDirectory)
        #expect(chosen.copyURL(in: directory).lastPathComponent == "\(chosen.fileID.uuidString).mp3")
        // Choosing again gives a new copy, so a running job keeps reading the old one.
        #expect(chosen.copyURL(in: directory) != other.copyURL(in: directory))
    }
}
