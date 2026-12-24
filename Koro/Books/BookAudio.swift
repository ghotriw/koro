import Foundation
import KoroLibrary
import SwiftData
import SwiftUI

// Phase 4a, step 5 (docs/books-speech.md, decisions 12 and 22): what the book's audio screen shows for each
// chapter, and which chapters its generate commands choose. Plain values and functions, so they are tested without
// the screen.

/// Where a chapter's audio stands on this device.
nonisolated enum ChapterAudioStatus: Equatable, Sendable {
    /// The chapter has no audio.
    case none
    /// The file is here and made with the book's settings, or from the user's file.
    case current
    /// Generated with other settings or for other text: it plays until the user generates it again.
    case outdated
    /// The chapter has audio whose file is not on this device.
    case missing
    /// The user freed the file on this device.
    case freed
}

extension Entry {
    /// The status of the chapter's audio. Decided from the stored `localAudioState`, not from the disk.
    func audioStatus(
        settings: BookSpeechSettings?, modelVersion: (SpeechEngineKind) -> String
    ) -> ChapterAudioStatus {
        guard audioHash != nil else { return .none }
        switch localAudioState {
        case .evicted: return .freed
        case .none, .missing: return .missing
        case .available:
            return hasOutdatedAudio(settings: settings, modelVersion: modelVersion) ? .outdated : .current
        }
    }
}

/// What a command of the audio screen does to a set of chapters.
nonisolated struct GenerationPlan: Equatable, Sendable {
    /// Chapters with no audio: queued with intent *create*.
    var create: [UUID] = []
    /// Chapters with outdated audio: queued with intent *replace*. The user is told how many files this replaces.
    var replace: [UUID] = []

    var count: Int { create.count + replace.count }
    var isEmpty: Bool { count == 0 }
}

nonisolated enum BookAudioCommands {
    /// Whether the generate commands take a chapter, given what the screen knows of it. A chapter with no text, such
    /// as a cover page, has nothing to speak.
    static func canGenerate(source: AudioSource, status: ChapterAudioStatus, textLength: Int?) -> Bool {
        guard source == .book, textLength != 0 else { return false }
        return status == .none || status == .outdated
    }

    /// The chapters among `chapters`, in book order, that Generate selected, Generate all and Generate from here
    /// queue (decision 22): source *book* with no audio, or with outdated audio. Chapters with current audio,
    /// missing or freed audio, chapters whose source is a user file and chapters with no text at all (a cover page
    /// of one image) are skipped.
    @MainActor
    static func generationPlan(
        for chapters: [Entry], settings: BookSpeechSettings?, modelVersion: (SpeechEngineKind) -> String
    ) -> GenerationPlan {
        var plan = GenerationPlan()
        for chapter in chapters {
            let status = chapter.audioStatus(settings: settings, modelVersion: modelVersion)
            guard canGenerate(source: chapter.audioSource, status: status, textLength: chapter.renderedTextLength)
            else { continue }
            if status == .none { plan.create.append(chapter.id) } else { plan.replace.append(chapter.id) }
        }
        return plan
    }

    /// The chapters from `start` to the end of the book.
    @MainActor
    static func chapters(from start: UUID, in chapters: [Entry]) -> [Entry] {
        guard let index = chapters.firstIndex(where: { $0.id == start }) else { return [] }
        return Array(chapters[index...])
    }

    /// What freeing a set of chapters did.
    struct FreeResult: Equatable {
        var freed = 0
        /// Chapters left because the session plays them, or intends to: freeing one would stop playback.
        var playing = 0
    }

    /// Frees generated audio that is on this device. A chapter with a job that makes its audio is left alone, and
    /// so is the chapter the session plays or is about to play. All are freed, or none when it cannot be saved.
    @MainActor
    static func free(
        _ chapters: [Entry], in context: ModelContext, queue: AudioQueue, session: PlaybackSession? = nil,
        save: (ModelContext) throws -> Void = { try $0.save() }
    ) throws -> FreeResult {
        var result = FreeResult()
        var candidates: [Entry] = []
        for chapter in chapters where queue.job(for: chapter.id) == nil {
            if let session, session.entryID == chapter.id, session.playWhenReady {
                if chapter.localAudioState == .available { result.playing += 1 }
            } else {
                candidates.append(chapter)
            }
        }
        try LibraryTransaction.run(in: context, changingAudioOf: candidates.map(\.id), save: save) { transaction in
            for chapter in candidates where (try? AudioLibrary.free(chapter, within: transaction)) != nil {
                result.freed += 1
            }
        }
        return result
    }

    /// Marks freed chapters as wanted back and returns how many. All are marked, or none when it cannot be saved.
    @MainActor
    static func requestFetch(
        _ chapters: [Entry], in context: ModelContext, save: (ModelContext) throws -> Void = { try $0.save() }
    ) throws -> Int {
        let freed = chapters.filter { $0.localAudioState == .evicted }
        guard !freed.isEmpty else { return 0 }
        try LibraryTransaction.run(in: context, save: save) { _ in freed.forEach(AudioLibrary.requestFetch) }
        return freed.count
    }

    /// The selected chapters, in book order.
    @MainActor
    static func chapters(selected: Set<UUID>, in chapters: [Entry]) -> [Entry] {
        chapters.filter { selected.contains($0.id) }
    }
}

extension AudioQueue {
    /// What queueing a plan did.
    struct QueueResult: Equatable {
        /// Chapters that got a job now.
        var queued = 0
        /// Chapters that already had a job.
        var alreadyQueued = 0
    }

    /// Queues batch jobs without duplicating existing requests.
    @discardableResult
    func queue(_ plan: GenerationPlan, in chapters: [Entry]) -> QueueResult {
        let byID = Dictionary(chapters.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var result = QueueResult()
        for (ids, intent) in [(plan.create, AudioJobIntent.create), (plan.replace, .replace)] {
            for id in ids {
                guard let chapter = byID[id] else { continue }
                let earlier = job(for: id)?.token
                guard let job = enqueue(chapter, intent: intent, priority: .batch) else { continue }
                if job.token == earlier { result.alreadyQueued += 1 } else { result.queued += 1 }
            }
        }
        return result
    }

    /// "Generate Again": the chapter's audio is made anew, whatever it is. Only for a source *book*.
    /// - Parameter deletingRecording: the user agreed to lose the recording it has, which may be the only copy: it goes on
    ///   the other devices too. Without that a chapter with a recording is left alone.
    @discardableResult
    func regenerate(_ chapter: Entry, deletingRecording: Bool = false) -> Bool {
        guard chapter.audioSource == .book, deletingRecording || !chapter.hasRecording else { return false }
        return enqueue(chapter, intent: .regenerate, priority: .batch) != nil
    }

    /// Removes the book's jobs that are not running: queued, blocked and failed. A running job is left to finish.
    /// Returns how many were removed.
    @discardableResult
    func cancelQueuedJobs(inBook folder: Folder) -> Int {
        let ids = Set(folder.entries.map(\.id))
        var removed = 0
        for job in jobs() where ids.contains(job.entryID) && job.state != .running {
            cancel(job.entryID)
            removed += 1
        }
        return removed
    }

    /// "Use the Book's Voice": the chapter's source goes back to the book. A job queued for the file is no longer
    /// needed, and the file chosen for the chapter is deleted with its copy (decision 13).
    func useBookVoice(
        for chapter: Entry, save: (ModelContext) throws -> Void = { try $0.save() }
    ) throws {
        guard let context else { return }
        try LibraryTransaction.run(in: context, save: save) { transaction in
            chapter.setAudioSource(.book)
            if let chosen = chosenFile(for: chapter.id) {
                transaction.discards(chosen.copyURL(in: copiesDirectory))
                context.delete(chosen)
            }
            endJob(of: chapter.id, within: transaction) { $0.intent == .align }
        }
    }
}

extension View {
    /// Asks before audio is generated in place of the entry's recording.
    func deletesRecording(of entry: Binding<Entry?>, _ generate: @escaping (Entry) -> Void) -> some View {
        alert(
            "Delete the Recording?",
            isPresented: Binding(get: { entry.wrappedValue != nil }, set: { if !$0 { entry.wrappedValue = nil } }),
            presenting: entry.wrappedValue
        ) { entry in
            Button("Generate and Delete Recording", role: .destructive) { generate(entry) }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text(
                "The audio of this text is your own recording. Generated audio replaces it, and it is deleted on your other "
                    + "devices too when they sync.")
        }
    }
}
