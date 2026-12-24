import AudioProcessing
import BookImport
import Combine
import Foundation
import KoroLibrary
import OSLog
import SwiftData
import os

#if os(iOS)
    import UIKit
#endif

@MainActor
final class TTSService: ObservableObject {
    nonisolated static let log = Logger(subsystem: "com.koro.tts", category: "generation")

    /// The engines, their voices and what is loaded. A change of theirs is a change here, for the screens.
    let engines = SpeechEngines()
    private var enginesChange: AnyCancellable?

    @Published var isGenerating = false
    /// The entry being generated, while `isGenerating`.
    @Published private(set) var generatingEntryID: UUID?
    @Published var progress: Float = 0.0
    @Published var estimatedTimeRemaining: TimeInterval? = nil

    /// Where the engines report how much of the text they have spoken, 0 to 1, and the time left if they know
    /// it. Set while `makeAudio` synthesizes; the progress only moves forward.
    private var synthesisReport: ((Double, TimeInterval?) -> Void)?

    static let shared = TTSService()

    private init() {
        enginesChange = engines.objectWillChange.sink { [weak self] in self?.objectWillChange.send() }
        Task.detached(priority: .utility) { PhononEngine.removeBundledCopy() }
    }

    // Voice choices survive idle unloading. Generation reloads the engine on demand.
    func canGenerate(voice voiceID: String) -> Bool {
        let kind = SpeechEngineKind(voiceID: voiceID)
        return !isGenerating && !engines.isLoading(voice: voiceID) && engines.isInstalled(kind)
            && engines.voices(for: kind).contains { $0.id == voiceID }
    }

    /// Makes the audio of `entry`, which is in the library, and installs it.
    func generateAudio(for entry: Entry, voiceName: String, speed: Double) async throws {
        let audioBefore = AudioLibrary.CurrentAudio(of: entry)
        let staged = try await makeSpeech(for: entry, voiceName: voiceName, speed: speed)
        do {
            try staged.requireUnchanged(entry, audio: audioBefore)
            try staged.install(in: entry)
        } catch {
            staged.discard()
            throw error
        }
    }

    /// Makes the audio of `entry` when its turn comes in `SpeechWork`. Changes nothing in the library; the entry need not
    /// be in one yet.
    func makeSpeech(for entry: Entry, voiceName: String, speed: Double) async throws -> StagedSpeech {
        let characters = entry.renderedTextLength ?? entry.body.utf16.count
        let charactersPerSecond = SpeechSpace.charactersPerSecond(in: entry.modelContext)
        let request = SpeechWork.Request(
            key: entry.id, kind: .generate, priority: .request, engine: SpeechEngineKind(voiceID: voiceName),
            spaceNeeded: {
                SpeechSpace.generation(
                    duration: SpeechSpace.estimatedDuration(
                        characters: characters, speed: speed, charactersPerSecond: charactersPerSecond))
            })
        return try await SpeechWork.shared.run(request) { report in
            try await self.makeAudio(for: entry, voiceName: voiceName, speed: speed, report: report)
        }
    }

    struct NothingToSpeak: LocalizedError {
        var errorDescription: String? { "The text has no words to read aloud." }
    }

    /// Renders and encodes the speech of `entry`'s text. Changes nothing in the entry or the library.
    func makeAudio(
        for entry: Entry, voiceName: String, speed: Double,
        report: @escaping @MainActor (WorkProgress) -> Void = { _ in }
    ) async throws -> StagedSpeech {
        engines.beginUse()
        isGenerating = true
        generatingEntryID = entry.id
        progress = 0.0
        estimatedTimeRemaining = nil

        #if os(macOS)
            let activity = ProcessInfo.processInfo.beginActivity(
                options: [.userInitiated, .idleSystemSleepDisabled], reason: "Generating book audio")
            defer { ProcessInfo.processInfo.endActivity(activity) }
        #else
            var bgTask: UIBackgroundTaskIdentifier = .invalid
            bgTask = UIApplication.shared.beginBackgroundTask(withName: "KokoroTTSGeneration") {
                if bgTask != .invalid {
                    UIApplication.shared.endBackgroundTask(bgTask)
                    bgTask = .invalid
                }
            }

            UIApplication.shared.isIdleTimerDisabled = true
        #endif

        defer {
            isGenerating = false
            generatingEntryID = nil
            estimatedTimeRemaining = nil
            engines.endUse()
            #if os(iOS)
                UIApplication.shared.isIdleTimerDisabled = false
                if bgTask != .invalid {
                    UIApplication.shared.endBackgroundTask(bgTask)
                    bgTask = .invalid
                }
            #endif
        }

        // What the audio is made from, and the identity of the timings, come from the projection read now: if the
        // text is edited while this renders, the timings are stale for the new text and count as absent.
        let spoken = entry.projection
        let cleanText = spoken.text
        let fileManager = FileManager.default

        let scratch = fileManager.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fileManager.createDirectory(at: scratch, withIntermediateDirectories: true)
        var keepsScratch = false
        defer { if !keepsScratch { try? fileManager.removeItem(at: scratch) } }
        let tempAudioURL = scratch.appendingPathComponent("speech.caf")
        let stagedAudioURL = scratch.appendingPathComponent("speech.m4a")

        // Synthesis is the first 90 %; encoding the rest.
        let synthesisShare: Float = 0.9
        synthesisReport = { [weak self] fraction, remaining in
            guard let self, self.isGenerating else { return }
            self.progress = max(self.progress, Float(fraction) * synthesisShare)
            if let remaining { self.estimatedTimeRemaining = remaining }
            report(
                WorkProgress(
                    fraction: Double(self.progress), stage: "Generating audio", remaining: self.estimatedTimeRemaining))
        }
        defer { synthesisReport = nil }

        let output = try SpeechOutput(url: tempAudioURL)
        try await synthesize(cleanText: cleanText, voiceName: voiceName, speed: speed, output: output)
        let allWordTokens = output.finishFile()
        // Symbols alone can give sound without a word.
        guard !allWordTokens.isEmpty else { throw NothingToSpeak() }

        // Check if temp file exists and has content
        if let attrs = try? fileManager.attributesOfItem(atPath: tempAudioURL.path),
            let size = attrs[.size] as? UInt64
        {
            Self.log.info("📁 Temp CAF file size: \(size, privacy: .public) bytes")
            if size == 0 {
                throw NSError(
                    domain: "TTSService", code: 5, userInfo: [NSLocalizedDescriptionKey: "Temp audio file is empty"])
            }
        }

        // Convert temporary CAF to final M4A using AVAssetWriter for precise control
        Self.log.info("📦 Compressing audio to M4A (64kbps)...")
        try Task.checkCancellation()
        synthesisReport = nil
        progress = max(progress, synthesisShare)
        estimatedTimeRemaining = nil
        report(WorkProgress(fraction: Double(progress), stage: "Encoding audio", remaining: nil))
        let encodingStart = Date()
        try await convertToM4A(inputURL: tempAudioURL, outputURL: stagedAudioURL) { [weak self] fraction in
            Task { @MainActor in
                guard let self, self.isGenerating else { return }
                let value = synthesisShare + (1 - synthesisShare) * Float(fraction)
                guard value > self.progress else { return }
                self.progress = min(value, 0.99)
                let elapsed = Date().timeIntervalSince(encodingStart)
                self.estimatedTimeRemaining =
                    fraction > 0.05 && fraction < 1 ? elapsed * (1 - fraction) / fraction : nil
                report(
                    WorkProgress(
                        fraction: Double(self.progress), stage: "Encoding audio", remaining: self.estimatedTimeRemaining
                    ))
            }
        }
        // The raw samples are the biggest file; the encoded audio no longer needs them.
        try? fileManager.removeItem(at: tempAudioURL)
        let encodedTokens = try JSONEncoder().encode(allWordTokens)

        let audioHash = try await Task.detached(priority: .utility) {
            try FileHashing.sha256(url: stagedAudioURL)
        }.value
        try Task.checkCancellation()

        keepsScratch = true
        return StagedSpeech(
            entryID: entry.id, directory: scratch, audioURL: stagedAudioURL, tokens: encodedTokens,
            audioHash: audioHash, textIdentity: spoken.identity, voice: voiceName,
            speed: SpeechInput.normalized(speed: speed),
            modelVersion: SpeechEngineKind(voiceID: voiceName).modelVersion)
    }

    /// A fill returns at a native boundary. Call again with .resume(end) when the
    /// lead drops to one minute. No engine or callback waits for playback.
    func stream(
        text: String, from start: SpeechStart, voiceName: String, speed: Double,
        to consumer: SpeechStream
    ) async throws -> Int {
        let offset = try await Task.detached { try start.offset(in: text) }.value
        guard offset < text.utf16.count, consumer.lead().needsRefill else { return offset }
        engines.beginUse()
        defer { engines.endUse() }
        let output = SpeechOutput(stream: consumer, offset: offset)
        let suffix = String(text[String.Index(utf16Offset: offset, in: text)...])
        try await synthesize(cleanText: suffix, voiceName: voiceName, speed: speed, output: output)
        try Task.checkCancellation()
        return output.end
    }

    private func synthesize(cleanText: String, voiceName: String, speed: Double, output: SpeechOutput) async throws {
        if let phononVoice = PhononVoices.name(fromVoiceID: voiceName) {
            try await renderPhonon(
                voice: phononVoice, speed: speed, cleanText: cleanText, output: output)
        } else {
            let engine = await engines.loadedKokoro()
            try Task.checkCancellation()
            guard let engine else {
                Self.log.error("❌ Cannot generate audio: Engine not initialized")
                throw CocoaError(.fileReadUnknown)
            }

            guard engine.voiceKeys.contains(voiceName) else {
                Self.log.error("❌ Voice \(voiceName, privacy: .public) not found")
                throw CocoaError(.fileNoSuchFile)
            }

            // NLTokenizer and the sentence cuts walk the whole text: keep them off the main actor.
            let (text, chunks) = await Task.detached(priority: .userInitiated) {
                let text = KokoroText.normalize(cleanText)
                return (text, KokoroText.splitIntoParagraphs(text))
            }.value
            Self.log.info("📝 Split text into \(chunks.count, privacy: .public) paragraphs")

            try await KokoroEngine.render(
                on: engine, voiceName: voiceName, speed: Float(speed), normalized: text, chunks: chunks,
                cleanText: cleanText,
                output: output
            ) { [weak self] in self?.synthesisReport?($0, $1) }
        }
    }

    private func renderPhonon(
        voice: String, speed: Double, cleanText: String, output: SpeechOutput
    ) async throws {
        let phononEngine = try await engines.loadedPhonon()
        try Task.checkCancellation()

        let totalChars = output.stream == nil ? cleanText.count : 0
        let startTime = Date()
        try await phononEngine.render(
            voice: voice, durationDelta: PhononSpeed.durationDelta(for: speed), text: cleanText, output: output
        ) { charsDone in
            guard output.stream == nil else { return }
            Task { @MainActor in
                self.reportProgress(charsDone: charsDone, totalChars: totalChars, since: startTime)
            }
        }
    }

    private func reportProgress(charsDone: Int, totalChars: Int, since startTime: Date) {
        guard isGenerating, totalChars > 0 else { return }
        let fraction = min(Double(charsDone) / Double(totalChars), 0.99)
        var remaining: TimeInterval?
        let timeElapsed = Date().timeIntervalSince(startTime)
        if charsDone > 0, timeElapsed > 0, charsDone < totalChars {
            let charactersPerSecond = Double(charsDone) / timeElapsed
            remaining = Double(totalChars - charsDone) / charactersPerSecond
        }
        synthesisReport?(fraction, remaining)
    }

    /// Encodes `inputURL`, and stops early when the calling task is cancelled: the encoder asks on its own queue,
    /// where `Task.isCancelled` is not available, so the flag is set from the cancellation handler.
    private func convertToM4A(
        inputURL: URL, outputURL: URL, progress: @escaping @Sendable (Double) -> Void
    ) async throws {
        let cancelled = OSAllocatedUnfairLock(initialState: false)
        try await withTaskCancellationHandler {
            try await AudioConverter.convert(
                inputURL: inputURL, outputURL: outputURL, profile: .kokoroSpeech,
                cancellationCheck: { cancelled.withLock { $0 } }, progress: progress)
        } onCancel: {
            cancelled.withLock { $0 = true }
        }
    }
}
