@preconcurrency import AVFoundation
import AudioProcessing
import BookImport
import Combine
import Foundation
import KoroKokoro
import KoroModels
import OSLog
import SwiftData
import os

#if os(iOS)
    import UIKit
#endif

/// Which engine speaks a voice: Phonon voice ids start with `phonon:`, every other id is Kokoro's.
nonisolated enum SpeechEngineKind: String, CaseIterable, Identifiable, Sendable {
    case phonon, kokoro

    var id: Self { self }
    var title: String { self == .phonon ? "Phonon" : "Kokoro" }

    init(voiceID: String) {
        self = PhononVoices.name(fromVoiceID: voiceID) == nil ? .kokoro : .phonon
    }
}

@MainActor
final class TTSService: ObservableObject {
    nonisolated static let log = Logger(subsystem: "com.koro.tts", category: "generation")

    private var engine: KokoroEngine?
    private var phononEngine: PhononEngine?
    private var phononLoadTask: Task<PhononEngine, Error>?
    /// The engine the speech settings last asked for; the other one is unloaded.
    private var selectedEngine: SpeechEngineKind?

    /// Set while `prepare(engine:)` loads Phonon, which compiles its models on first use.
    @Published private(set) var isPreparingPhonon = false
    /// Phonon's voices come from its manifest, so they can be chosen before the download.
    let phononVoices: [VoiceInfo]
    @Published private var initializationTask: Task<Void, Never>?

    @Published var isGenerating = false
    private var isStreaming = false
    /// The entry being generated, while `isGenerating`.
    @Published private(set) var generatingEntryID: UUID?
    @Published var isReady = false
    @Published var progress: Float = 0.0
    @Published var estimatedTimeRemaining: TimeInterval? = nil
    @Published var availableVoices: [VoiceInfo] = []

    private var unloadTask: Task<Void, Never>?
    /// Where the engines report how much of the text they have spoken, 0 to 1, and the time left if they know
    /// it. Set while `makeAudio` synthesizes; the progress only moves forward.
    private var synthesisReport: ((Double, TimeInterval?) -> Void)?

    static let shared = TTSService()

    nonisolated struct VoiceInfo: Identifiable, Hashable, Codable {
        let id: String
        let name: String
        let flag: String
        let genderEmoji: String

        var displayName: String {
            "\(flag) \(genderEmoji) \(name)"
        }

        /// Kokoro ids are `<accent><gender>_<name>`, such as `af_heart`.
        static func kokoro(id: String) -> VoiceInfo {
            let flag = id.hasPrefix("a") ? "🇺🇸" : (id.hasPrefix("b") ? "🇬🇧" : "👤")
            let gender = id.dropFirst().first
            return VoiceInfo(
                id: id, name: id.split(separator: "_").last?.capitalized ?? id, flag: flag,
                genderEmoji: gender == "f" ? "👩" : (gender == "m" ? "👨" : "👤"))
        }
    }

    private init() {
        // Engine is loaded on demand via prepareEngine() — call sites
        // (generation sheet onAppear, generateAudio()) trigger it explicitly.
        availableVoices = Self.kokoroVoices(
            manifestFiles: ModelStore.shared.pack("kokoro")?.files.map(\.path),
            directory: ModelStore.shared.modelDirectory("kokoro"))
        phononVoices = PhononVoices.voices(
            manifestFiles: ModelStore.shared.pack(PhononVoices.packID)?.files.map(\.path),
            directory: ModelStore.shared.modelDirectory(PhononVoices.packID))
        Task.detached(priority: .utility) { PhononEngine.removeBundledCopy() }
    }

    /// The manifest names the voices, so they can be chosen before the download. Without one,
    /// only a local development pack has a folder, and its files are listed instead.
    nonisolated static func kokoroVoices(manifestFiles: [String]?, directory: URL?) -> [VoiceInfo] {
        let ids =
            manifestFiles.map { files in
                files.filter { $0.hasPrefix("voices/") && $0.hasSuffix(".bin") }
                    .map { String($0.dropFirst("voices/".count).dropLast(".bin".count)) }
            } ?? directory.map(CoreMLVoice.voiceIDs) ?? []
        return ids.map(VoiceInfo.kokoro).sorted { $0.name < $1.name }
    }

    var isKokoroInstalled: Bool { ModelStore.shared.modelDirectory("kokoro") != nil }
    var isPhononInstalled: Bool { ModelStore.shared.modelDirectory(PhononVoices.packID) != nil }

    func prepareEngine() async {
        unloadTask?.cancel()

        // The models may have been removed since they were loaded.
        if isReady && !isKokoroInstalled && !isGenerating && !isStreaming {
            engine = nil
            isReady = false
        }
        if isReady { return }

        // If we are currently initializing, await that task
        if let task = initializationTask {
            _ = await task.result
            return
        }

        // Otherwise, start initialization
        let task = Task {
            await performInitialization()
        }
        self.initializationTask = task
        _ = await task.result
    }

    private func performInitialization() async {
        // Double check isReady inside the task
        if isReady {
            self.initializationTask = nil
            return
        }

        Self.log.info("🚀 Starting TTS Engine initialization...")

        guard let pack = ModelStore.shared.modelDirectory("kokoro") else {
            Self.log.info("Kokoro models are not downloaded yet")
            initializationTask = nil
            return
        }
        // Without a manifest (a local development pack) there is no revision to name the cache by.
        let cache =
            ModelStore.shared.cacheDirectory(for: "kokoro")
            ?? URL.cachesDirectory.appending(path: "Koro/Models/kokoro/local")

        let engine = await Task.detached(priority: .userInitiated) {
            KokoroEngine(pack: pack, compiledModelCache: cache)
        }.value
        // Switched to Phonon while Kokoro was loading: list its voices but don't hold its memory.
        let keepEngine = selectedEngine != .phonon || isGenerating || isStreaming
        if keepEngine {
            self.engine = engine
        }

        self.isReady = keepEngine
        self.initializationTask = nil
        Self.log.info("✅ TTS Engine Ready with \(engine.voiceKeys.count, privacy: .public) voices.")
    }

    /// Loads `kind` for the speech settings and unloads the other engine, so only one holds memory.
    func prepare(engine kind: SpeechEngineKind) async {
        unloadTask?.cancel()
        selectedEngine = kind
        switch kind {
        case .kokoro:
            unloadPhonon()
            await prepareEngine()
        case .phonon:
            unloadKokoro()
            // The models may have been removed since they were loaded.
            if !isPhononInstalled && !isGenerating && !isStreaming { phononEngine = nil }
            guard isPhononInstalled else { return }
            isPreparingPhonon = true
            defer { isPreparingPhonon = phononLoadTask != nil }
            do {
                _ = try await loadedPhonon()
            } catch {
                Self.log.error("❌ Phonon failed to load: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    /// The voices the settings offer for `kind`.
    func voices(for kind: SpeechEngineKind) -> [VoiceInfo] {
        kind == .phonon ? phononVoices : availableVoices
    }

    /// Whether `voiceID`'s engine is still getting ready, so generation should wait.
    func isLoading(voice voiceID: String) -> Bool {
        let kind = SpeechEngineKind(voiceID: voiceID)
        return kind == .phonon ? isPreparingPhonon : initializationTask != nil
    }

    // Voice choices survive idle unloading. Generation reloads the engine on demand.
    func canGenerate(voice voiceID: String) -> Bool {
        let kind = SpeechEngineKind(voiceID: voiceID)
        return !isGenerating && !isLoading(voice: voiceID) && voices(for: kind).contains { $0.id == voiceID }
            && (kind == .phonon ? isPhononInstalled : isKokoroInstalled)
    }

    /// The loaded Phonon engine, loading it once even when asked for concurrently.
    private func loadedPhonon() async throws -> PhononEngine {
        if let phononEngine { return phononEngine }
        guard let directory = ModelStore.shared.modelDirectory(PhononVoices.packID) else {
            throw CocoaError(.fileNoSuchFile)
        }
        let task = phononLoadTask ?? Task { try await PhononEngine.load(directory: directory) }
        phononLoadTask = task
        defer { phononLoadTask = nil }
        let loaded = try await task.value
        // Switched back to Kokoro while loading: keep memory for the engine in use.
        if selectedEngine == .kokoro && !isGenerating && !isStreaming { return loaded }
        phononEngine = loaded
        return loaded
    }

    /// A load still in progress is left to finish: it sees the selected engine and drops its
    /// result, and choosing Kokoro again meanwhile joins it instead of starting a second load.
    private func unloadKokoro() {
        guard !isGenerating, !isStreaming, isReady else { return }
        Self.log.info("🔁 Switching to Phonon: unloading Kokoro")
        engine = nil
        isReady = false
    }

    private func unloadPhonon() {
        guard !isGenerating, !isStreaming, phononEngine != nil else { return }
        Self.log.info("🔁 Switching to Kokoro: unloading Phonon")
        phononEngine = nil
    }

    /// Makes the audio of `entry`, which is in the library, and installs it.
    func generateAudio(for entry: Entry, voiceName: String, speed: Double) async throws {
        let audioBefore = AlignmentBookCreationService.CurrentAudio(of: entry)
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
        unloadTask?.cancel()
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
            scheduleUnload()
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
        unloadTask?.cancel()
        isStreaming = true
        defer {
            isStreaming = false
            scheduleUnload()
        }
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
            // Ensure engine is ready before starting
            if !isReady {
                await prepareEngine()
            }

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
        let phononEngine = try await loadedPhonon()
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

    /// Frees the loaded engine after a minute of no generation, as after one.
    func scheduleIdleUnload() {
        guard !isGenerating, !isStreaming else { return }
        scheduleUnload()
    }

    private func scheduleUnload() {
        unloadTask?.cancel()
        unloadTask = Task {
            try? await Task.sleep(nanoseconds: 60 * 1_000_000_000)  // 1 minute
            if !Task.isCancelled {
                await unloadEngine()
            }
        }
    }

    func unloadEngine() async {
        guard (isReady || phononEngine != nil) && !isGenerating && !isStreaming else { return }

        Self.log.info("🧹 Inactivity timeout: Unloading TTS Engine to free memory...")
        phononEngine = nil
        // Only a finished Kokoro load is dropped; one in progress keeps its task to be joined.
        if isReady {
            engine = nil
            isReady = false
            initializationTask = nil
        }
    }

}
