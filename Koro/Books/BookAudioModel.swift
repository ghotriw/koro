import Foundation
import KoroLibrary
import Observation
import SwiftData

/// One chapter of the book's audio screen, as plain values: what its row shows and what its menu offers. The row
/// is compared by these values, so a row whose chapter did not change is not evaluated again.
struct BookAudioRowData: Equatable, Identifiable {
    struct JobInfo: Equatable {
        var state: AudioJobState
        var intent: AudioJobIntent
        var message: String?
    }

    let id: UUID
    var title: String
    var status: ChapterAudioStatus
    var source: AudioSource
    var audioLine: String
    var sourceLine: String
    var job: JobInfo?
    var hasChosenFile: Bool
    /// The generate commands take this chapter.
    var canGenerate: Bool
    /// They take this chapter or one after it: "Generate from Here to the End" has something to do.
    var canGenerateFromHere = false
    /// Audio that was generated (not chosen), so it can be freed.
    var hasGeneratedAudio: Bool

    /// The chapter has text. One with none, such as a cover page of one image, cannot be selected; every other
    /// chapter can, and the commands skip what they do not apply to.
    var canSelect: Bool
}

/// What a row's menu asks for. One handler of the screen carries them out, keyed by the chapter.
enum BookAudioRowCommand {
    case retry, cancelJob, generate, generateAgain, generateFromHere
    case fetch, free, chooseFile, align, useBookVoice
}

/// The data of the book's audio screen: the primary chapters in order, their statuses and rows, the counts. It is
/// worked out when the book's chapters, their audio fields, the jobs or the book's speech settings change, and
/// never while a view body is evaluated: the screen's view is made again by its parent on every update of the
/// navigation stack, and that must cost almost nothing.
@MainActor @Observable
final class BookAudioModel {
    private(set) var rows: [BookAudioRowData] = []
    private(set) var outdatedCount = 0
    private(set) var summary = ""
    private(set) var hasJobsToCancel = false
    /// "Generate All" has a chapter to take.
    var canGenerateAny: Bool { rows.first?.canGenerateFromHere ?? false }

    @ObservationIgnored private(set) var chapters: [Entry] = []
    @ObservationIgnored private var chaptersByID: [UUID: Entry] = [:]
    @ObservationIgnored private var folder: Folder?
    @ObservationIgnored private var context: ModelContext?
    @ObservationIgnored private var refreshScheduled = false

    func chapter(_ id: UUID) -> Entry? { chaptersByID[id] }

    /// Starts following the book. Does nothing when it already does.
    func start(folder: Folder, context: ModelContext) {
        guard self.folder == nil else { return }
        self.folder = folder
        self.context = context
        refresh()
    }

    /// Looks again at what observation cannot see: jobs and chosen files that were added or removed.
    func invalidate() { refresh() }

    private struct Snapshot {
        var chapters: [Entry]
        var rows: [BookAudioRowData]
        var outdated: Int
        var summary: String
        var hasJobsToCancel: Bool
    }

    private func refresh() {
        guard let folder, let context else { return }
        let snapshot = withObservationTracking {
            Self.snapshot(of: folder, in: context)
        } onChange: { [weak self] in
            Task { @MainActor in self?.scheduleRefresh() }
        }
        chapters = snapshot.chapters
        chaptersByID = Dictionary(snapshot.chapters.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        if rows != snapshot.rows { rows = snapshot.rows }
        if outdatedCount != snapshot.outdated { outdatedCount = snapshot.outdated }
        if summary != snapshot.summary { summary = snapshot.summary }
        if hasJobsToCancel != snapshot.hasJobsToCancel { hasJobsToCancel = snapshot.hasJobsToCancel }
    }

    /// Many changes arrive together (a save touches many chapters): one refresh follows them.
    private func scheduleRefresh() {
        guard !refreshScheduled else { return }
        refreshScheduled = true
        Task { @MainActor in
            refreshScheduled = false
            refresh()
        }
    }

    private static func snapshot(of folder: Folder, in context: ModelContext) -> Snapshot {
        let chapters = folder.primaryChapters
        let settings = folder.speechSettings
        let versions = Dictionary(uniqueKeysWithValues: SpeechEngineKind.allCases.map { ($0, $0.modelVersion) })
        let folderID = folder.id
        let jobs =
            (try? context.fetch(FetchDescriptor<AudioJob>(predicate: #Predicate { $0.folderID == folderID }))) ?? []
        let jobsByChapter = Dictionary(jobs.map { ($0.entryID, $0) }, uniquingKeysWith: { first, _ in first })
        let chosen =
            (try? context.fetch(FetchDescriptor<ChosenAudioFile>())) ?? []
        let chosenByChapter = Dictionary(chosen.map { ($0.entryID, $0) }, uniquingKeysWith: { first, _ in first })

        let statuses = chapters.map { chapter in
            chapter.audioStatus(settings: settings, modelVersion: { versions[$0] ?? "" })
        }
        let charactersPerSecond =
            statuses.contains(.none)
            ? SpeechSpace.charactersPerSecond(in: context) : SpeechSpace.defaultCharactersPerSecond
        let speed = settings?.speed ?? 1

        var rows: [BookAudioRowData] = []
        rows.reserveCapacity(chapters.count)
        var outdated = 0
        for (chapter, status) in zip(chapters, statuses) {
            let source = chapter.audioSource
            if source == .book && status == .outdated { outdated += 1 }
            let origin = chapter.audioOrigin
            let file = chosenByChapter[chapter.id]
            let job = jobsByChapter[chapter.id].map {
                BookAudioRowData.JobInfo(state: $0.state, intent: $0.intent, message: $0.message)
            }
            rows.append(
                BookAudioRowData(
                    id: chapter.id, title: chapter.title, status: status, source: source,
                    audioLine: audioLine(
                        status: status, origin: origin, characters: chapter.renderedTextLength, speed: speed,
                        charactersPerSecond: charactersPerSecond),
                    sourceLine: sourceLine(source: source, chosenName: file?.originalName), job: job,
                    hasChosenFile: file != nil,
                    canGenerate: BookAudioCommands.canGenerate(
                        source: source, status: status, textLength: chapter.renderedTextLength),
                    hasGeneratedAudio: origin?.generated != nil, canSelect: chapter.renderedTextLength != 0))
        }

        var anyLater = false
        for index in rows.indices.reversed() {
            anyLater = anyLater || rows[index].canGenerate
            rows[index].canGenerateFromHere = anyLater
        }
        let queued = jobs.filter { $0.state == .queued || $0.state == .blocked }.count
        let running = jobs.filter { $0.state == .running }.count
        let failed = jobs.filter { $0.state == .failed }.count
        var parts: [String] = []
        if running > 0 { parts.append("\(running) in progress") }
        if queued > 0 { parts.append("\(queued) queued") }
        if failed > 0 { parts.append("\(failed) failed") }
        let summary = parts.isEmpty ? "Audio is made while the app is open." : parts.joined(separator: " · ")
        return Snapshot(
            chapters: chapters, rows: rows, outdated: outdated, summary: summary,
            hasJobsToCancel: jobs.contains { $0.state != .running })
    }

    private static func audioLine(
        status: ChapterAudioStatus, origin: AudioOrigin?, characters: Int?, speed: Double,
        charactersPerSecond: Double
    ) -> String {
        let made = origin.map(BookAudioText.describe) ?? "No audio"
        switch status {
        case .none:
            let seconds = SpeechSpace.estimatedDuration(
                characters: characters ?? 0, speed: speed, charactersPerSecond: charactersPerSecond)
            return "No audio · about \(BookAudioText.minutes(seconds))"
        case .current: return made
        case .outdated: return "Outdated · \(made)"
        case .missing: return "Not on this device · \(made)"
        case .freed: return "Freed on this device · \(made)"
        }
    }

    private static func sourceLine(source: AudioSource, chosenName: String?) -> String {
        switch source {
        case .book: return "Source: the book's voice"
        case .userFile:
            if let chosenName { return "Source: \(chosenName)" }
            return "Source: an audio file · choose a file on this device"
        }
    }
}
