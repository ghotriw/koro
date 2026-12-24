import Foundation
import SwiftData
import Testing

@testable import Koro
@testable import KoroLibrary

/// The book's audio screen (docs/books-speech.md, decisions 12 and 22): the status of each chapter and the chapters
/// each command chooses.
@MainActor
@Suite struct BookAudioTests {
    private let version: (SpeechEngineKind) -> String = { _ in "r" }
    private let settings = BookSpeechSettings(
        voice: "af_heart", speed: 1, updatedAt: Date(timeIntervalSince1970: 1_000))

    private func chapter(
        _ hash: String? = nil, state: LocalAudioState = .available, origin: AudioOrigin? = nil,
        source: AudioSource = .book
    ) -> Entry {
        let entry = Entry(title: "Chapter", body: "Some text.")
        entry.audioHash = hash
        entry.localAudioState = state
        entry.audioOrigin = origin
        if source == .userFile { entry.setAudioSource(.userFile) }
        return entry
    }

    private func generated(for entry: Entry, voice: String = "af_heart", speed: Double = 1) -> AudioOrigin {
        SpeechInput.origin(textIdentity: entry.textIdentity, voice: voice, speed: speed, modelVersion: "r")
    }

    // MARK: Status

    @Test func theStatusFollowsTheAudioAndTheLocalState() {
        #expect(chapter().audioStatus(settings: settings, modelVersion: version) == .none)

        let current = chapter("h")
        current.audioOrigin = generated(for: current)
        #expect(current.audioStatus(settings: settings, modelVersion: version) == .current)

        let outdated = chapter("h")
        outdated.audioOrigin = generated(for: outdated, speed: 1.5)
        #expect(outdated.audioStatus(settings: settings, modelVersion: version) == .outdated)

        let file = chapter("h", origin: .userFile(name: "a.mp3"), source: .userFile)
        #expect(file.audioStatus(settings: settings, modelVersion: version) == .current)

        #expect(chapter("h", state: .missing).audioStatus(settings: settings, modelVersion: version) == .missing)
        // An entry record that arrived before its file has the hash and no local state yet.
        #expect(chapter("h", state: .none).audioStatus(settings: settings, modelVersion: version) == .missing)
        #expect(chapter("h", state: .evicted).audioStatus(settings: settings, modelVersion: version) == .freed)
    }

    @Test func changingTheBooksVoiceMarksGeneratedAudioOutdatedAndNothingElse() {
        let entry = chapter("h")
        entry.audioOrigin = generated(for: entry)
        let other = BookSpeechSettings(voice: "bf_emma", speed: 1, updatedAt: Date(timeIntervalSince1970: 2_000))
        #expect(entry.audioStatus(settings: settings, modelVersion: version) == .current)
        #expect(entry.audioStatus(settings: other, modelVersion: version) == .outdated)
        #expect(entry.audioHash == "h")  // the audio stays
    }

    // MARK: Which chapters a command chooses

    @Test func theGenerationPlanTakesChaptersWithNoAudioOrOutdatedAudioWhoseSourceIsTheBook() {
        let none = chapter()
        let outdated = chapter("h")
        outdated.audioOrigin = generated(for: outdated, voice: "bf_emma")
        let current = chapter("h")
        current.audioOrigin = generated(for: current)
        let missing = chapter("h", state: .missing)
        let freed = chapter("h", state: .evicted)
        let file = chapter(source: .userFile)
        let plan = BookAudioCommands.generationPlan(
            for: [none, outdated, current, missing, freed, file], settings: settings, modelVersion: version)
        #expect(plan.create == [none.id])
        #expect(plan.replace == [outdated.id])
        #expect(plan.count == 2)
        #expect(!plan.isEmpty)
    }

    @Test func theGenerationPlanSkipsAChapterWithNoText() {
        let cover = chapter()
        cover.renderedTextLength = 0
        let text = chapter()
        text.renderedTextLength = 120
        let plan = BookAudioCommands.generationPlan(for: [cover, text], settings: settings, modelVersion: version)
        #expect(plan.create == [text.id])
    }

    @Test func aChapterCanBeGeneratedOnlyWithTextAndABookSourceAndNoCurrentAudio() {
        #expect(BookAudioCommands.canGenerate(source: .book, status: .none, textLength: 10))
        #expect(BookAudioCommands.canGenerate(source: .book, status: .outdated, textLength: nil))
        #expect(!BookAudioCommands.canGenerate(source: .book, status: .none, textLength: 0))
        #expect(!BookAudioCommands.canGenerate(source: .book, status: .current, textLength: 10))
        #expect(!BookAudioCommands.canGenerate(source: .userFile, status: .none, textLength: 10))
    }

    @Test func aPlanOfNothingIsEmpty() {
        let current = chapter("h")
        current.audioOrigin = generated(for: current)
        #expect(
            BookAudioCommands.generationPlan(for: [current], settings: settings, modelVersion: version).isEmpty)
    }

    @Test func fromHereToTheEndAndSelectedKeepBookOrder() {
        let chapters = (0..<5).map { _ in chapter() }
        #expect(BookAudioCommands.chapters(from: chapters[2].id, in: chapters).map(\.id) == chapters[2...].map(\.id))
        #expect(BookAudioCommands.chapters(from: UUID(), in: chapters).isEmpty)
        let picked: Set<UUID> = [chapters[4].id, chapters[1].id]
        #expect(
            BookAudioCommands.chapters(selected: picked, in: chapters).map(\.id) == [chapters[1].id, chapters[4].id])
    }

    // MARK: The queue

    @Test func aPlanQueuesBatchJobsOfTheUserWithTheirIntentsAndNeverASecondJob() async throws {
        let library = try BookLibrary(chapters: [.silent, .silent, .silent], speech: true)
        defer { library.cleanUp() }
        let queue = try #require(library.queue)
        let outdated = library.entries[1]
        outdated.audioHash = "old"
        outdated.localAudioState = .available
        outdated.audioOrigin = generated(for: outdated, voice: "bf_emma")
        let plan = BookAudioCommands.generationPlan(
            for: library.entries, settings: library.folder.speechSettings, modelVersion: version)
        #expect(plan.create == [library.entries[0].id, library.entries[2].id])
        #expect(plan.replace == [outdated.id])

        #expect(queue.queue(plan, in: library.entries) == .init(queued: 3, alreadyQueued: 0))
        #expect(queue.jobs().count == 3)
        #expect(queue.jobs().allSatisfy { $0.priority == .batch })
        #expect(queue.job(for: outdated.id)?.intent == .replace)
        #expect(queue.job(for: outdated.id)?.recordedAudioHash == "old")
        #expect(queue.job(for: library.entries[0].id)?.intent == .create)
        // Again: the chapters have jobs.
        #expect(queue.queue(plan, in: library.entries) == .init(queued: 0, alreadyQueued: 3))
        #expect(queue.jobs().count == 3)
        for job in queue.jobs() { queue.cancel(job.entryID) }
    }

    @Test func playingAFileQueuesNothingAndExplicitGenerationSurvivesPause() async throws {
        let library = try BookLibrary(chapters: [.audio, .silent, .silent, .silent], speech: true)
        defer { library.cleanUp() }
        let queue = try #require(library.queue)
        let session = library.session
        session.play(library.entries[0].id)
        session.syncQueue()
        #expect(queue.jobs().isEmpty)

        // The first chapter is the one being played.
        let candidates = Array(library.entries[1...])
        let plan = BookAudioCommands.generationPlan(
            for: candidates, settings: library.folder.speechSettings, modelVersion: version)
        let result = queue.queue(plan, in: candidates)
        #expect(result == .init(queued: 3, alreadyQueued: 0))
        #expect(queue.queue(plan, in: candidates) == .init(queued: 0, alreadyQueued: 3))
        session.pause()
        try await Task.sleep(for: .milliseconds(100))
        #expect(queue.jobs().count == 3)
        library.fake.releaseAll()
        try await library.wait { queue.jobs().isEmpty }
        #expect(library.entries[1].audioHash != nil && library.entries[2].audioHash != nil)
    }

    @Test func generateAgainQueuesARegenerationEvenForCurrentAudioButNotForAFile() async throws {
        let library = try BookLibrary(chapters: [.silent, .silent], speech: true)
        defer { library.cleanUp() }
        let queue = try #require(library.queue)
        let current = library.entries[0]
        current.audioHash = "h"
        current.audioOrigin = generated(for: current)
        #expect(queue.regenerate(current))
        #expect(queue.job(for: current.id)?.intent == .regenerate)

        let file = library.entries[1]
        file.setAudioSource(.userFile)
        #expect(!queue.regenerate(file))
        #expect(queue.job(for: file.id) == nil)
        queue.cancel(current.id)

        // The user's own recording, of a chapter that went back to the book's voice.
        current.audioOrigin = nil
        #expect(current.hasRecording && !queue.regenerate(current))
        #expect(queue.job(for: current.id) == nil)
        #expect(queue.regenerate(current, deletingRecording: true))
        queue.cancel(current.id)
    }

    @Test func cancellingQueuedJobsLeavesTheRunningOne() async throws {
        let library = try BookLibrary(chapters: [.silent, .silent, .silent, .silent], speech: true)
        defer { library.cleanUp() }
        let queue = try #require(library.queue)
        for entry in library.entries {
            queue.enqueue(entry, intent: .create, priority: .batch)
        }
        try await library.wait { queue.jobs().contains { $0.state == .running } }
        queue.job(for: library.entries[3].id)?.state = .failed
        #expect(queue.cancelQueuedJobs(inBook: library.folder) == 3)
        #expect(queue.jobs().count == 1)
        #expect(queue.jobs().first?.state == .running)
        queue.cancel(queue.jobs()[0].entryID)
    }

    @Test func changingTheSettingsQueuesNothing() async throws {
        let library = try BookLibrary(chapters: [.silent], speech: true)
        defer { library.cleanUp() }
        let queue = try #require(library.queue)
        let entry = library.entries[0]
        entry.audioHash = "h"
        entry.localAudioState = .available
        entry.audioOrigin = generated(for: entry)
        library.folder.setSpeechSettings(voice: "bf_emma", speed: 1.2, now: Date(timeIntervalSince1970: 3_000))
        #expect(entry.audioStatus(settings: library.folder.speechSettings, modelVersion: version) == .outdated)
        try await Task.sleep(for: .milliseconds(50))
        #expect(queue.jobs().isEmpty)
    }

    @Test func useTheBooksVoiceGoesBackToTheBookAndDeletesTheChosenFile() async throws {
        let library = try BookLibrary(chapters: [.silent], speech: true)
        defer { library.cleanUp() }
        let queue = try #require(library.queue)
        let entry = library.entries[0]
        entry.setAudioSource(.userFile)
        let chosen = ChosenAudioFile(entryID: entry.id, originalName: "a.mp3", fileExtension: "mp3")
        try FileManager.default.createDirectory(at: ChosenAudioFile.directory, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: chosen.copyURL())
        library.context.insert(chosen)

        try queue.useBookVoice(for: entry)
        #expect(entry.audioSource == .book)
        #expect(!FileManager.default.fileExists(atPath: chosen.copyURL().path))
        #expect(try library.context.fetch(FetchDescriptor<ChosenAudioFile>()).isEmpty)
        // The chapter is generated by the book's voice again.
        #expect(queue.enqueue(entry, intent: .create, priority: .batch) != nil)
        queue.cancel(entry.id)
    }

    // MARK: The voice the screen shows

    @Test func theVoicePickerKeepsAStoredVoiceThatIsNotAvailable() {
        let available = [VoiceInfo.kokoro(id: "af_heart"), .kokoro(id: "bf_emma")]
        let listed = BookVoiceChoices.options(stored: "af_heart", available: available)
        #expect(listed.map(\.id) == ["af_heart", "bf_emma"])
        let unknown = BookVoiceChoices.options(stored: "zz_gone", available: available)
        #expect(unknown.map(\.id) == ["zz_gone", "af_heart", "bf_emma"])
        #expect(unknown[0].label == "Gone (unavailable)")
        #expect(BookVoiceChoices.options(stored: "x_y", available: []).map(\.id) == ["x_y"])
    }

    @Test func theVoicePickerDoesNotCallAVoiceUnavailableWhileTheListLoads() {
        #expect(BookVoiceChoices.options(stored: "af_heart", available: []).map(\.label) == ["Heart"])
    }

    @Test func switchingEnginesTakesTheEnginesRememberedVoiceAndSpeed() throws {
        let defaults = try #require(UserDefaults(suiteName: "RememberedSpeechTests"))
        defaults.removePersistentDomain(forName: "RememberedSpeechTests")
        defer { defaults.removePersistentDomain(forName: "RememberedSpeechTests") }
        let available = [VoiceInfo.kokoro(id: "bf_emma"), .kokoro(id: "af_heart")]
        // Nothing remembered: the default voice and speed, not the first voice.
        let fresh = RememberedSpeech.switchTo(.kokoro, available: available, defaults: defaults)
        #expect(fresh?.voice == "af_heart" && fresh?.speed == 1.0)
        defaults.set("bf_emma", forKey: "lastKokoroVoice")
        defaults.set(1.15, forKey: "lastKokoroSpeed")
        let remembered = RememberedSpeech.switchTo(.kokoro, available: available, defaults: defaults)
        #expect(remembered?.voice == "bf_emma" && remembered?.speed == 1.15)
        // A remembered voice the list lacks falls back to the first one; an empty Kokoro list keeps the voice.
        defaults.set("zz_gone", forKey: "lastKokoroVoice")
        #expect(RememberedSpeech.switchTo(.kokoro, available: available, defaults: defaults)?.voice == "bf_emma")
        #expect(RememberedSpeech.switchTo(.kokoro, available: [], defaults: defaults)?.voice == "zz_gone")
        #expect(RememberedSpeech.switchTo(.phonon, available: [], defaults: defaults) == nil)
    }

    // MARK: A long book

    /// The screen works out every chapter's status in one pass of each body evaluation. For a long book that is a
    /// hash per chapter: measured here for 382 chapters (docs/books-library.md, the long-book check).
    @Test func theStatusOfALongBookIsWorkedOutQuickly() {
        let chapters = (0..<382).map { index -> Entry in
            let entry = chapter("h\(index)")
            entry.audioOrigin = generated(for: entry, voice: index.isMultiple(of: 2) ? "af_heart" : "bf_emma")
            return entry
        }
        let versions = Dictionary(uniqueKeysWithValues: SpeechEngineKind.allCases.map { ($0, "r") })
        let started = ContinuousClock.now
        let statuses = chapters.map { $0.audioStatus(settings: settings, modelVersion: { versions[$0] ?? "" }) }
        let elapsed = ContinuousClock.now - started
        print("BOOKAUDIO status of 382 chapters:", elapsed)
        #expect(statuses.filter { $0 == .outdated }.count == 191)
        #expect(elapsed < .seconds(2))
    }

    // MARK: Words

    @Test func theAudioIsDescribedByWhatMadeIt() {
        let kokoro = AudioOrigin.generated(
            .init(voice: "af_heart", speed: 1.25, modelVersion: "r", speechInputHash: "x"))
        // The number follows the locale.
        let speed = 1.25.formatted(.number.precision(.fractionLength(0...2)))
        #expect(BookAudioText.describe(kokoro) == "Kokoro · Heart · \(speed)×")
        #expect(BookAudioText.describe(.userFile(name: "Глава 1.mp3")) == "Audio file · Глава 1.mp3")
        #expect(BookAudioText.minutes(20) == "under a minute")
        #expect(BookAudioText.minutes(27 * 60) == "27 min")
        #expect(BookAudioText.minutes(4 * 3600) == "4 h 0 min")
    }
}
