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
        case transcript = "Preparing transcript"
        case audio = "Preparing audio"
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
    @Published private(set) var progress = 0.0

    private var worker: Task<AlignmentBookArtifact, Error>?
    private var cancellation: AlignmentCancellationToken?

    func cancel() {
        guard canCancel else { return }
        cancellation?.cancel()
        ESpeakReferenceSynthesizer.cancel()
        worker?.cancel()
        stage = .cancelling
    }

    struct TextReplacementRequired: Error {}

    func create(
        audioURL: URL, markdown: String, title: String, tempo: Double = 1,
        target: BookTarget, replaceText: Bool = false, modelContext: ModelContext
    ) async throws -> Entry {
        guard !isRunning else { throw CancellationError() }
        isRunning = true
        progress = 0.02
        stage = .transcript
        let cancellation = AlignmentCancellationToken()
        self.cancellation = cancellation

        let progressHandler: @Sendable (BookProgress) -> Void = { [weak self] message in
            Task { @MainActor [weak self] in
                guard let self, self.cancellation === cancellation, self.canCancel else { return }
                self.updateProgress(for: message)
            }
        }
        let preserveText: Bool
        switch target {
        case .new: preserveText = false
        case .existing: preserveText = !replaceText
        }
        let worker = Task.detached(priority: .userInitiated) {
            try await Self.buildArtifact(
                audioURL: audioURL, markdown: markdown, title: title,
                tempo: tempo, preserveText: preserveText, cancellation: cancellation,
                progress: progressHandler)
        }
        self.worker = worker

        do {
            let artifact = try await withTaskCancellationHandler {
                try await worker.value
            } onCancel: {
                cancellation.cancel()
                ESpeakReferenceSynthesizer.cancel()
                worker.cancel()
            }
            defer { try? FileManager.default.removeItem(at: artifact.workingDirectory) }
            try Task.checkCancellation()
            guard !cancellation.isCancelled else { throw CancellationError() }

            stage = .saving
            progress = 0.96
            let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            let storedAudioURL = documents.appendingPathComponent("\(UUID().uuidString).m4a")
            if case .existing(let entry) = target {
                guard entry.modelContext === modelContext, !entry.isDeleted,
                    entry.body.utf8.elementsEqual(markdown.utf8), entry.audioFileURL == nil
                else {
                    throw AlignmentError.invalidInput("The entry changed. Reopen it and try again.")
                }
            }
            // Keep unrelated pending changes safe if saving the alignment fails.
            try modelContext.save()
            let entry: Entry
            switch target {
            case .new(let folder):
                let nextOrder = folder.entries.map(\.sortOrder).max().map { $0 + 1 } ?? 0
                entry = Entry(
                    title: artifact.title, body: artifact.body,
                    sortOrder: nextOrder, folder: folder)
                modelContext.insert(entry)
            case .existing(let existing):
                entry = existing
            }
            do {
                try AudioLibrary.install(
                    artifact.audioURL, as: storedAudioURL, in: entry, tokens: artifact.tokens,
                    timingsIdentity: artifact.textIdentity, hash: artifact.audioHash,
                    update: { entry in
                        // Here, so that the place in the old text is settled against the old audio first.
                        if !entry.body.utf8.elementsEqual(artifact.body.utf8) {
                            entry.replaceBody(artifact.body)
                            NoteAnchoring.reanchorNotes(of: entry, in: modelContext)
                        }
                        entry.importedAudio = true
                        entry.recordBodyIdentity()
                        entry.markAsUpdated()
                    },
                    commit: { try modelContext.save() })
            } catch {
                modelContext.rollback()
                try? FileManager.default.removeItem(at: storedAudioURL)
                throw error
            }
            progress = 1
            stage = .done
            isRunning = false
            self.worker = nil
            self.cancellation = nil
            return entry
        } catch {
            stage = error is CancellationError || cancellation.isCancelled ? .cancelled : .failed
            if self.worker?.isCancelled == true { cancellation.cancel() }
            isRunning = false
            self.worker = nil
            self.cancellation = nil
            throw error
        }
    }

    private func updateProgress(for event: BookProgress) {
        let next: (Stage, Double)
        switch event {
        case .preparingAudio: next = (.audio, 0.03)
        case .synthesizing: next = (.synthesis, 0.18)
        case .alignment(.referenceFeatures): next = (.reference, 0.30)
        case .alignment(.sourceFeatures): next = (.source, 0.43)
        case .alignment(.coarsePass): next = (.coarse, 0.55)
        case .alignment(.finePass): next = (.fine, 0.70)
        case .alignment(.forward(let row, let total)):
            guard total > 0, stage == .coarse || stage == .fine else { return }
            let fraction = Double(row) / Double(total)
            next = (stage, stage == .coarse ? 0.55 + 0.14 * fraction : 0.70 + 0.20 * fraction)
        case .alignment(.diagnostic): return
        }
        guard next.1 >= progress else { return }
        (stage, progress) = next
    }

    private nonisolated static func buildArtifact(
        audioURL: URL, markdown: String, title: String,
        tempo: Double, preserveText: Bool, cancellation: AlignmentCancellationToken,
        progress: @escaping @Sendable (BookProgress) -> Void
    ) async throws -> AlignmentBookArtifact {
        try Task.checkCancellation()
        guard tempo.isFinite, (0.5...2).contains(tempo) else {
            throw AlignmentError.invalidInput("Playback tempo must be between 0.5 and 2.0")
        }
        let transcript = try AlignmentTranscript.prepare(markdown: markdown)
        guard !transcript.speechText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw AlignmentError.invalidInput("The selected text contains no spoken words")
        }
        let projection = MarkdownProjection.make(body: transcript.displayMarkdown)
        guard projection.text == transcript.displayText else {
            throw AlignmentError.invalidInput("Koro's Markdown renderer does not match alignment text ranges")
        }

        if preserveText && !transcript.displayMarkdown.utf8.elementsEqual(markdown.utf8) {
            throw TextReplacementRequired()
        }

        let workingDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("KoroAlignment-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: workingDirectory, withIntermediateDirectories: true)
        do {
            let run = try await BookAlignment.run(
                source: audioURL, transcript: transcript,
                directory: workingDirectory, tempo: tempo, cancellation: cancellation, progress: progress)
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
                body: transcript.displayMarkdown,
                title: bookTitle,
                tokens: tokenData,
                textIdentity: projection.identity,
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
    let body: String
    let title: String
    let tokens: Data
    /// The identity of the text the timings were aligned to.
    let textIdentity: TextIdentity
    let audioHash: String
    let fileSize: Int64?
}

enum BookTarget {
    case new(Folder)
    case existing(Entry)
}
