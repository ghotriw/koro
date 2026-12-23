import AVFoundation
import AudioProcessing
import BookImport
import Combine
import Foundation
import SpeechAlignmentCore
import SpeechAlignmentRuntime
import SwiftData

@MainActor
final class AlignmentBookCreationService: ObservableObject {
    @Published private(set) var isRunning = false
    enum Stage: String {
        case idle = ""
        case waiting = "Waiting for other audio"
        case transcript = "Preparing transcript"
        case audio = "Preparing audio"
        case converting = "Converting audio"
        case synthesis = "Synthesizing reference"
        case reference = "Analyzing reference speech"
        case source = "Analyzing book audio"
        case coarse = "Aligning chapters"
        case fine = "Refining word timings"
        case saving = "Saving book to library"
        case cancelling = "Cancelling…"
        case cancelled = "Cancelled"
        case failed = "Creation failed"
        case done = "Book created"
    }

    @Published private(set) var stage: Stage = .idle
    var canCancel: Bool { isRunning && stage != .saving && stage != .cancelling }
    @Published private(set) var progress = 0.0 {
        didSet { onProgress?(workProgress) }
    }
    private var stagePercent: Int?
    var workProgress: WorkProgress {
        WorkProgress(
            fraction: progress, stage: stage.rawValue,
            remaining: nil,
            stagePercent: [.converting, .coarse, .fine].contains(stage) ? stagePercent : nil)
    }
    var onProgress: (@MainActor (WorkProgress) -> Void)?

    /// Who waits for the turn in `SpeechWork`.
    enum Scheduling {
        /// The service asks for the turn itself, as the reader's own command does.
        case own
        /// The caller already holds the turn, as a job of `AudioQueue` does.
        case inSlot
    }

    private var worker: Task<AlignmentBookArtifact, Error>?
    /// The token of the run in progress, or of the last one.
    private var cancellation: AlignmentCancellationToken?
    /// What `SpeechWork` knows this alignment by.
    private var workKey: UUID?

    func cancel() {
        guard canCancel else { return }
        cancellation?.cancel()
        ESpeakReferenceSynthesizer.cancel()
        worker?.cancel()
        if let workKey { SpeechWork.shared.cancel(workKey) }
        stage = .cancelling
    }

    struct TextReplacementRequired: Error {}

    func create(
        audioURL: URL, markdown: String, title: String, tempo: Double = 1,
        target: BookTarget, replaceText: Bool = false, modelContext: ModelContext,
        scheduling: Scheduling = .own, displayName: String? = nil, beforeInstall: (() throws -> Void)? = nil
    ) async throws -> Entry {
        guard !isRunning else { throw CancellationError() }
        isRunning = true
        stage = .waiting
        progress = 0.02
        // The alignment waits for its turn in `SpeechWork`, which may also interrupt it for a more urgent job:
        // the aligning then starts over.
        let key: UUID
        if case .existing(let entry) = target { key = entry.id } else { key = UUID() }
        workKey = key
        defer { workKey = nil }
        let preserveText: Bool
        switch target {
        case .new: preserveText = false
        case .existing: preserveText = !replaceText
        }
        // A chapter's text lives in its document and is never replaced: align to the projection read now. If the
        // chapter changes meanwhile, the check below refuses the result.
        let audioBefore: CurrentAudio?
        if case .existing(let entry) = target { audioBefore = CurrentAudio(of: entry) } else { audioBefore = nil }
        var chapter: TextProjection?
        if case .existing(let entry) = target, entry.contentKind == .document { chapter = entry.projection }
        let chapterProjection = chapter
        let request = SpeechWork.Request(
            key: key, kind: .align, priority: .request,
            spaceNeeded: {
                let duration = try await AVURLAsset(url: audioURL).load(.duration).seconds
                let size = (try? FileManager.default.attributesOfItem(atPath: audioURL.path)[.size] as? Int64) ?? 0
                return SpeechSpace.alignment(duration: duration.isFinite ? duration : 0, fileSize: size)
            })

        do {
            let artifact: AlignmentBookArtifact
            switch scheduling {
            case .own:
                artifact = try await SpeechWork.shared.run(request) { _ in
                    try await self.buildArtifact(
                        audioURL: audioURL, markdown: markdown, chapter: chapterProjection, title: title,
                        tempo: tempo, preserveText: preserveText)
                }
            case .inSlot:
                artifact = try await buildArtifact(
                    audioURL: audioURL, markdown: markdown, chapter: chapterProjection, title: title, tempo: tempo,
                    preserveText: preserveText)
            }
            let cancellation = self.cancellation ?? AlignmentCancellationToken()
            defer { try? FileManager.default.removeItem(at: artifact.workingDirectory) }
            try Task.checkCancellation()
            guard !cancellation.isCancelled else { throw CancellationError() }

            stage = .saving
            progress = 0.96
            let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            let storedAudioURL = documents.appendingPathComponent(UUID().uuidString).appendingPathExtension(
                artifact.audioURL.pathExtension)
            if case .existing(let entry) = target {
                try Self.requireUnchanged(
                    entry, markdown: markdown, chapter: chapter, audio: audioBefore, in: modelContext)
                // What the caller also needs unchanged, such as the job and the file it was queued with.
                try beforeInstall?()
            }
            var changed: [UUID] = []
            switch target {
            case .existing(let entry): changed = [entry.id]
            case .new(let folder): try LibraryCommands.requireInLibrary(folder)
            }
            let entry = try LibraryTransaction.run(in: modelContext, changingAudioOf: changed) { transaction in
                let entry: Entry
                switch target {
                case .new(let folder):
                    let nextOrder = folder.entries.map(\.sortOrder).max().map { $0 + 1 } ?? 0
                    entry = Entry(
                        title: artifact.title, body: artifact.body ?? "",
                        sortOrder: nextOrder, folder: folder)
                    modelContext.insert(entry)
                case .existing(let existing):
                    entry = existing
                }
                try AudioLibrary.install(
                    artifact.audioURL, as: storedAudioURL, in: entry, tokens: artifact.tokens,
                    timingsIdentity: artifact.text.identity, text: artifact.text, hash: artifact.audioHash,
                    within: transaction
                ) { entry in
                    // Here, so that the place in the old text is settled against the old audio first.
                    if let body = artifact.body, !entry.body.utf8.elementsEqual(body.utf8) {
                        entry.replaceBody(body)
                        NoteAnchoring.reanchorNotes(of: entry, in: modelContext)
                    }
                    entry.audioOrigin = .userFile(name: displayName ?? artifact.sourceName)
                    entry.recordBodyIdentity()
                    entry.markAsUpdated()
                }
                return entry
            }
            progress = 1
            stage = .done
            isRunning = false
            self.worker = nil
            self.cancellation = nil
            return entry
        } catch {
            stage = error is CancellationError || self.cancellation?.isCancelled == true ? .cancelled : .failed
            if self.worker?.isCancelled == true { self.cancellation?.cancel() }
            isRunning = false
            self.worker = nil
            self.cancellation = nil
            throw error
        }
    }

    /// One run of the alignment, which `SpeechWork` calls when it is this request's turn, and again if it is
    /// interrupted.
    private func buildArtifact(
        audioURL: URL, markdown: String, chapter: TextProjection?, title: String, tempo: Double, preserveText: Bool
    ) async throws -> AlignmentBookArtifact {
        stage = .transcript
        progress = 0.02
        let cancellation = AlignmentCancellationToken()
        self.cancellation = cancellation
        let progressHandler: @Sendable (BookProgress) -> Void = { [weak self] message in
            Task { @MainActor [weak self] in
                guard let self, self.cancellation === cancellation, self.canCancel else { return }
                self.updateProgress(for: message)
            }
        }
        let encoding = AlignmentPreferences.current()
        let worker = Task.detached(priority: .userInitiated) {
            try await Self.buildArtifact(
                audioURL: audioURL, markdown: markdown, chapter: chapter, title: title,
                tempo: tempo, preserveText: preserveText, encoding: encoding, cancellation: cancellation,
                progress: progressHandler)
        }
        self.worker = worker
        return try await withTaskCancellationHandler {
            try await worker.value
        } onCancel: {
            cancellation.cancel()
            ESpeakReferenceSynthesizer.cancel()
            worker.cancel()
        }
    }

    func updateProgress(for event: BookProgress) {
        let next: (Stage, Double)
        var stageFraction: Double?
        switch event {
        case .preparingAudio: next = (.audio, 0.03)
        case .convertingAudio(let fraction):
            guard fraction.isFinite, (0...1).contains(fraction), stage != .synthesis else { return }
            stageFraction = fraction
            next = (.converting, 0.03 + 0.15 * fraction)
        case .synthesizing: next = (.synthesis, 0.18)
        case .alignment(.referenceFeatures): next = (.reference, 0.30)
        case .alignment(.sourceFeatures): next = (.source, 0.43)
        case .alignment(.coarsePass): next = (.coarse, 0.55)
        case .alignment(.finePass): next = (.fine, 0.70)
        case .alignment(.forward(let row, let total)):
            guard total > 0, stage == .coarse || stage == .fine else { return }
            let fraction = Double(row) / Double(total)
            stageFraction = fraction
            next = (stage, stage == .coarse ? 0.55 + 0.14 * fraction : 0.70 + 0.20 * fraction)
        case .alignment(.diagnostic): return
        }
        guard next.1 >= progress else { return }
        stagePercent = stageFraction.map { Int(($0 * 100).rounded()) }
        (stage, progress) = next
    }

    /// The text an alignment runs on and what it stores of it.
    struct PreparedText {
        let transcript: AlignmentTranscript
        /// The projection the timings are aligned to.
        let projection: TextProjection
        /// The Markdown to store; nil for a chapter, whose text is never replaced.
        let body: String?
    }

    /// Prepares the transcript of a chapter's text, or of Markdown. Throws `TextReplacementRequired` when stored
    /// Markdown would change and `preserveText` is set.
    nonisolated static func prepareText(markdown: String, chapter: TextProjection?, preserveText: Bool) throws
        -> PreparedText
    {
        let transcript: AlignmentTranscript
        let projection: TextProjection
        if let chapter {
            // The chapter's own text is the transcript, so word ranges are coordinates in it.
            transcript = try AlignmentTranscript.prepare(renderedText: chapter.text)
            projection = chapter
        } else {
            transcript = try AlignmentTranscript.prepare(markdown: markdown)
            projection = MarkdownProjection.make(body: transcript.displayMarkdown)
        }
        guard !transcript.speechText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw AlignmentError.invalidInput("The selected text contains no spoken words")
        }
        guard projection.text == transcript.displayText else {
            throw AlignmentError.invalidInput("Koro's Markdown renderer does not match alignment text ranges")
        }
        if chapter == nil, preserveText, !transcript.displayMarkdown.utf8.elementsEqual(markdown.utf8) {
            throw TextReplacementRequired()
        }
        return PreparedText(
            transcript: transcript, projection: projection, body: chapter == nil ? transcript.displayMarkdown : nil)
    }

    /// The audio an entry had when alignment started, or none. Aligning replaces it, so it must not have changed
    /// (realigned, regenerated, synced, removed or added) meanwhile: the new audio would overwrite a newer one.
    nonisolated struct CurrentAudio: Equatable, Sendable {
        var hash: String?
        var file: String?

        /// Nil when the entry has no audio.
        init?(of entry: Entry) {
            guard entry.audioFileURL != nil || entry.audioHash != nil else { return nil }
            hash = entry.audioHash
            file = entry.audioFileURL?.lastPathComponent
        }
    }

    /// The entry must still be the one that was aligned: same store, same text, the same audio (or still none).
    static func requireUnchanged(
        _ entry: Entry, markdown: String, chapter: TextProjection?, audio: CurrentAudio?,
        in modelContext: ModelContext
    ) throws {
        let changed = AlignmentError.invalidInput("The entry changed. Reopen it and try again.")
        // First: nothing else of a deleted entry may be read.
        guard entry.modelContext === modelContext, !entry.isDeleted else { throw changed }
        let isSameText =
            if let chapter { entry.projection.identity == chapter.identity } else {
                entry.body.utf8.elementsEqual(markdown.utf8)
            }
        guard isSameText, CurrentAudio(of: entry) == audio else { throw changed }
    }

    private nonisolated static func buildArtifact(
        audioURL: URL, markdown: String, chapter: TextProjection?, title: String,
        tempo: Double, preserveText: Bool, encoding: AlignmentEncoding, cancellation: AlignmentCancellationToken,
        progress: @escaping @Sendable (BookProgress) -> Void
    ) async throws -> AlignmentBookArtifact {
        try Task.checkCancellation()
        guard tempo.isFinite, (0.5...2).contains(tempo) else {
            throw AlignmentError.invalidInput("Playback tempo must be between 0.5 and 2.0")
        }
        let text = try prepareText(markdown: markdown, chapter: chapter, preserveText: preserveText)
        let transcript = text.transcript
        let projection = text.projection

        let workingDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("KoroAlignment-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: workingDirectory, withIntermediateDirectories: true)
        do {
            let run = try await BookAlignment.run(
                source: audioURL, transcript: transcript,
                directory: workingDirectory, tempo: tempo, encoding: encoding, cancellation: cancellation,
                progress: progress)
            let finalAudioURL = run.audioURL
            let aligned = run.result
            let wordTokens = aligned.tokens.map { token in
                WordToken(
                    word: token.word,
                    nsRange: NSRange(location: token.nsRange[0], length: token.nsRange[1]),
                    startTime: token.startTime, endTime: token.endTime)
            }
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            let tokenData = try encoder.encode(wordTokens)
            let attributes = try FileManager.default.attributesOfItem(atPath: finalAudioURL.path)
            let hash = try FileHashing.sha256(url: finalAudioURL)
            let bookTitle =
                title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? (transcript.title ?? audioURL.deletingPathExtension().lastPathComponent)
                : title.trimmingCharacters(in: .whitespacesAndNewlines)
            return AlignmentBookArtifact(
                workingDirectory: workingDirectory,
                audioURL: finalAudioURL,
                sourceName: audioURL.lastPathComponent,
                body: text.body,
                title: bookTitle,
                tokens: tokenData,
                text: AudioLibrary.TimedText(projection),
                audioHash: hash,
                fileSize: attributes[.size] as? Int64
            )
        } catch {
            try? FileManager.default.removeItem(at: workingDirectory)
            throw error
        }
    }
}

private struct AlignmentBookArtifact: Sendable {
    let workingDirectory: URL
    let audioURL: URL
    /// The name of the file the user chose, which the aligned copy does not keep.
    let sourceName: String
    /// Nil for a chapter: its text is never replaced.
    let body: String?
    let title: String
    let tokens: Data
    /// The text the timings were aligned to.
    let text: AudioLibrary.TimedText
    let audioHash: String
    let fileSize: Int64?
}

enum BookTarget {
    case new(Folder)
    case existing(Entry)
}
