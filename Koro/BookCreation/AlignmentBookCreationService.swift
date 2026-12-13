import Foundation
import Combine
import SwiftData
import SpeechAlignmentCore
import SpeechAlignmentRuntime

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

    func create(audioURL: URL, markdown: String, title: String, tempo: Double = 1,
                folder: Folder, modelContext: ModelContext) async throws -> Entry {
        guard !isRunning else { throw CancellationError() }
        let expectedDisplayText = MarkdownTextHelper.cleanText(
            from: try AlignmentTranscript.prepare(markdown: markdown).displayMarkdown
        )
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
        let worker = Task.detached(priority: .userInitiated) {
            try Self.buildArtifact(audioURL: audioURL, markdown: markdown, title: title,
                                   tempo: tempo, cancellation: cancellation,
                                   expectedDisplayText: expectedDisplayText,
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
            try FileManager.default.moveItem(at: artifact.audioURL, to: storedAudioURL)
            let nextOrder = folder.entries.map(\.sortOrder).max().map { $0 + 1 } ?? 0
            let entry = Entry(title: artifact.title, body: artifact.body,
                              sortOrder: nextOrder, folder: folder)
            entry.audioFileURL = storedAudioURL
            entry.tokens = artifact.tokens
            entry.audioHash = artifact.audioHash
            entry.bodyHash = FileHashing.sha256(string: artifact.body)
            entry.fileSize = artifact.fileSize
            modelContext.insert(entry)
            entry.markAsUpdated()
            do {
                try modelContext.save()
            } catch {
                modelContext.delete(entry)
                try? modelContext.save()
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

    private nonisolated static func buildArtifact(audioURL: URL, markdown: String, title: String,
                                                  tempo: Double, cancellation: AlignmentCancellationToken,
                                                  expectedDisplayText: String,
                                                  progress: @escaping @Sendable (BookProgress) -> Void) throws -> AlignmentBookArtifact {
        try Task.checkCancellation()
        guard tempo.isFinite, (0.5...2).contains(tempo) else {
            throw AlignmentError.invalidInput("Playback tempo must be between 0.5 and 2.0")
        }
        let transcript = try AlignmentTranscript.prepare(markdown: markdown)
        guard !transcript.speechText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw AlignmentError.invalidInput("The selected text contains no spoken words")
        }
        guard expectedDisplayText == transcript.displayText else {
            throw AlignmentError.invalidInput("Koro's Markdown renderer does not match alignment text ranges")
        }

        let workingDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("KoroAlignment-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: workingDirectory, withIntermediateDirectories: true)
        do {
            let run = try BookAlignment.run(source: audioURL, transcript: transcript,
                directory: workingDirectory, tempo: tempo, cancellation: cancellation, progress: progress)
            let finalAudioURL = run.audioURL
            let aligned = run.result
            let wordTokens = aligned.tokens.map { token in
                WordToken(word: token.word,
                          nsRange: NSRange(location: token.nsRange[0], length: token.nsRange[1]),
                          startTime: token.startTime, endTime: token.endTime)
            }
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            let tokenData = try encoder.encode(wordTokens)
            let attributes = try FileManager.default.attributesOfItem(atPath: finalAudioURL.path)
            let hash = try FileHashing.sha256(url: finalAudioURL)
            let bookTitle = title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? (transcript.title ?? audioURL.deletingPathExtension().lastPathComponent)
                : title.trimmingCharacters(in: .whitespacesAndNewlines)
            return AlignmentBookArtifact(
                workingDirectory: workingDirectory,
                audioURL: finalAudioURL,
                body: transcript.displayMarkdown,
                title: bookTitle,
                tokens: tokenData,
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
    let audioHash: String
    let fileSize: Int64?
}
