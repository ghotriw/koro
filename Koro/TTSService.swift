@preconcurrency import AVFoundation
import AudioProcessing
import BookImport
import Combine
import Foundation
import KoroKokoro
import KoroModels
import MisakiKit
import NaturalLanguage
import OSLog
import SwiftData
import os

#if os(iOS)
    import UIKit
#endif
#if canImport(CoreAI)  // absent from the iOS Simulator SDK
    import CoreAI
    import MisakiCoreAIFallback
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

    private var engine: Engine?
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

    nonisolated static func kokoroPhonemizer(british: Bool, fallback: G2PFallback?) throws -> EnglishG2P {
        // System language assets can be unavailable in the host process.
        try EnglishG2P(british: british, tagger: .bundled, fallback: fallback)
    }

    // Misaki emits "3", ":", "47". A literal colon adds a pause and can
    // become a TextChunk boundary. Keep one source span for timing and lookup.
    nonisolated static func kokoroTokens(_ text: String, g2p: EnglishG2P) -> [MToken] {
        let tokens = g2p.phonemize(text: text).1
        guard text.contains(":") || text.contains(".") else { return tokens }
        var result: [MToken] = []
        var index = 0
        while index < tokens.count {
            let first = tokens[index]
            if first.text.first?.isNumber == true,
                let time = clockTime(in: tokens, at: index)
            {
                let end = tokens[time.last]
                result.append(
                    MToken(
                        text: time.spelling, tokenRange: first.tokenRange.lowerBound..<end.tokenRange.upperBound,
                        whitespace: end.whitespace, phonemes: g2p.phonemize(text: time.reading).0
                    ))
                index = time.last + 1
            } else {
                result.append(first)
                index += 1
            }
        }
        return result
    }

    // Adapt xn-ptts times.rs to Misaki: H:MM is three tokens, H.MMam is one.
    // Keep decimals, ratios with single digits and longer timestamps unchanged.
    nonisolated private static func clockTime(
        in tokens: [MToken], at start: Int
    ) -> (last: Int, spelling: String, reading: String)? {
        func hasColon(after i: Int) -> Bool {
            i >= 0 && i + 2 < tokens.count && tokens[i].whitespace.isEmpty && tokens[i + 1].text == ":"
                && tokens[i + 1].whitespace.isEmpty && tokens[i + 2].text.first?.isNumber == true
        }

        var spelling = tokens[start].text
        var last = start
        if hasColon(after: start) {
            last += 2
            guard !hasColon(after: start - 2), !hasColon(after: last) else { return nil }
            spelling += ":" + tokens[last].text
        } else if !spelling.contains(".") {
            return nil
        }
        guard let match = spelling.wholeMatch(of: #/([0-9]{1,2})([:.])([0-5][0-9])(AM|PM|am|pm)?/#),
            let hour = Int(match.1), hour < 24, let minute = Int(match.3)
        else { return nil }
        let separate = last + 1 < tokens.count && ["a.m.", "p.m."].contains(tokens[last + 1].text.lowercased())
        if match.4 != nil || separate {
            guard (1...12).contains(hour) else { return nil }
        } else {
            guard match.2 == ":" else { return nil }
            let context = tokens[..<start].suffix(4).map { $0.text + $0.whitespace }.joined()
            let ratio = #/\bratio(?:\s+(?:is|was|of))?\s*[:=]?\s*$/#.ignoresCase()
            if context.firstMatch(of: ratio) != nil { return nil }
        }

        var reading = String(hour)
        if minute > 0 {
            reading += minute < 10 ? " oh \(minute)" : " \(minute)"
        }
        if let suffix = match.4 { reading += " " + suffix.uppercased() }
        return (last, spelling, reading)
    }

    private actor Engine {
        nonisolated let pack: URL
        private let compiledModelCache: URL
        private var loadedVoice: (name: String, synth: CoreMLVoice, g2p: EnglishG2P)?
        nonisolated let voiceKeys: Set<String>

        init(pack: URL, compiledModelCache: URL) {
            self.pack = pack
            self.compiledModelCache = compiledModelCache
            voiceKeys = Set(CoreMLVoice.voiceIDs(in: pack))
        }

        func synthesizerAndPhonemizer(for name: String) async throws -> (CoreMLVoice, EnglishG2P) {
            if let loadedVoice, loadedVoice.name == name {
                return (loadedVoice.synth, loadedVoice.g2p)
            }
            // Match the existing idle timeout. Release the previous voice and
            // its model buffers before opening another one.
            loadedVoice = nil
            let data = try Data(contentsOf: pack.appendingPathComponent("voices/\(name).bin"))

            let british = name.hasPrefix("b")
            #if canImport(CoreAI)
                let fallback = try await CoreAIBartFallback(
                    british: british, modelsDirectory: CoreMLVoice.pronunciationModels, options: .cpuOnly
                ) { error in
                    TTSService.log.error("BART pronunciation failed: \(error.localizedDescription)")
                }
            #else
                let fallback: G2PFallback? = nil
            #endif
            let g2p = try TTSService.kokoroPhonemizer(british: british, fallback: fallback)
            let synth = try CoreMLVoice(
                voice: VoiceTable.decode(data), pack: pack,
                compiledModelCache: compiledModelCache)
            loadedVoice = (name, synth, g2p)
            return (synth, g2p)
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
            Engine(pack: pack, compiledModelCache: cache)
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

    /// Audio made for an entry and not yet installed: the encoded file, its word timings and what it was made from.
    /// Lives in its own scratch folder until `install` moves it out or `discard` removes it.
    nonisolated struct StagedSpeech: Sendable {
        let entryID: UUID
        let directory: URL
        let audioURL: URL
        let tokens: Data
        let audioHash: String
        /// The identity of the text the audio was made from, read when generation started.
        let textIdentity: TextIdentity
        let voice: String
        let speed: Double
        let modelVersion: String

        var origin: AudioOrigin {
            SpeechInput.origin(textIdentity: textIdentity, voice: voice, speed: speed, modelVersion: modelVersion)
        }

        func discard() { try? FileManager.default.removeItem(at: directory) }
    }

    /// Makes the audio of `entry` and installs it. The making waits for its turn in `SpeechWork`; `validate` runs
    /// between the making and the installing, and may throw to discard the result.
    func generateAudio(
        for entry: Entry, voiceName: String, speed: Double, priority: SpeechWork.Priority = .request,
        order: Int = 0, validate: (StagedSpeech) throws -> Void = { _ in }
    ) async throws {
        let characters = entry.renderedTextLength ?? entry.body.utf16.count
        let charactersPerSecond = SpeechSpace.charactersPerSecond(in: entry.modelContext)
        let request = SpeechWork.Request(
            key: entry.id, kind: .generate, priority: priority, order: order,
            engine: SpeechEngineKind(voiceID: voiceName),
            spaceNeeded: {
                SpeechSpace.generation(
                    duration: SpeechSpace.estimatedDuration(
                        characters: characters, speed: speed, charactersPerSecond: charactersPerSecond))
            })
        let audioBefore = AlignmentBookCreationService.CurrentAudio(of: entry)
        // A new entry is stored only once it has its audio.
        let wasStored = entry.modelContext != nil
        let staged = try await SpeechWork.shared.run(request) { report in
            try await self.makeAudio(for: entry, voiceName: voiceName, speed: speed, report: report)
        }
        do {
            try validate(staged)
            try Self.requireUnchanged(entry, since: staged, audio: audioBefore, wasStored: wasStored)
            try install(staged, in: entry)
        } catch {
            staged.discard()
            throw error
        }
    }

    struct NothingToSpeak: LocalizedError {
        var errorDescription: String? { "The text has no words to read aloud." }
    }

    struct EntryChanged: LocalizedError {
        var errorDescription: String? { "The entry changed while its audio was being made. Generate it again." }
    }

    /// The text or the audio can change while speech is made: an edit, a sync. So can the entry be deleted, and its
    /// properties must not be read then.
    /// - Parameter wasStored: the entry was in the library when the making began.
    static func requireUnchanged(
        _ entry: Entry, since staged: StagedSpeech, audio: AlignmentBookCreationService.CurrentAudio?,
        wasStored: Bool
    ) throws {
        guard !wasStored || entry.modelContext != nil, !entry.isDeleted, entry.textIdentity == staged.textIdentity,
            AlignmentBookCreationService.CurrentAudio(of: entry) == audio
        else { throw EntryChanged() }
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

    /// Makes `staged` the audio of `entry` and saves an entry that is in a library; the replaced file is deleted only
    /// after that. Throws, leaving the entry and its audio as they were, when the file cannot be put in place or the
    /// change cannot be saved; the caller then discards `staged`.
    func install(
        _ staged: StagedSpeech, in entry: Entry, save: (ModelContext) throws -> Void = { try $0.save() }
    ) throws {
        let documentsURL = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        // Named by the entry and the audio, so the name is stable but other audio never lands on the current file:
        // if the save fails, the old audio is still there.
        let finalAudioURL = documentsURL.appendingPathComponent(
            Self.audioFileName(entryID: entry.id, audioHash: staged.audioHash))
        // A new entry is in no library yet: its caller inserts and saves it.
        let context = entry.modelContext
        // Keep unrelated pending changes safe if saving the audio fails.
        try context?.save()
        let previousName = entry.audioFileURL?.lastPathComponent
        do {
            try AudioLibrary.install(
                staged.audioURL, as: finalAudioURL, in: entry, tokens: staged.tokens,
                timingsIdentity: staged.textIdentity, hash: staged.audioHash,
                update: { entry in
                    entry.audioOrigin = staged.origin
                    entry.recordBodyIdentity()
                    entry.markAsUpdated()
                },
                commit: { if let context { try save(context) } })
        } catch {
            context?.rollback()
            // The same audio made again has the name of the current file, which the entry still uses.
            if previousName != finalAudioURL.lastPathComponent {
                try? FileManager.default.removeItem(at: finalAudioURL)
            }
            throw error
        }
        staged.discard()
        progress = 1.0
    }

    /// `tts-<entry id>-<first 8 hex of the audio's hash>.m4a`. The entry's id is stable across launches (unlike
    /// `persistentModelID.hashValue`, which is seeded per run) and the hash tells different audio apart.
    nonisolated static func audioFileName(entryID: UUID, audioHash: String) -> String {
        "tts-\(entryID.uuidString)-\(audioHash.prefix(8)).m4a"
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
                let text = Self.normalizeText(cleanText)
                return (text, Self.splitIntoParagraphs(text))
            }.value
            Self.log.info("📝 Split text into \(chunks.count, privacy: .public) paragraphs")

            try await Self.render(
                engine: engine, service: self, voiceName: voiceName, speed: Float(speed),
                normalized: text, chunks: chunks, cleanText: cleanText, output: output
            )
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

    #if os(iOS)
        /// Whether the app is active, readable off the main thread. The hybrid generator uses Metal,
        /// which iOS denies in the background, and one failure turns it off until relaunch.
        nonisolated private static let appIsActive = OSAllocatedUnfairLock(initialState: true)
        private static var activityObservers: [NSObjectProtocol] = []

        private static func trackAppActivity() {
            let active = UIApplication.shared.applicationState == .active
            appIsActive.withLock { $0 = active }
            guard activityObservers.isEmpty else { return }
            let center = NotificationCenter.default
            activityObservers = [
                center.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { _ in
                    appIsActive.withLock { $0 = true }
                },
                center.addObserver(forName: UIApplication.willResignActiveNotification, object: nil, queue: .main) {
                    _ in
                    appIsActive.withLock { $0 = false }
                },
            ]
        }
    #endif

    private static func render(
        engine: isolated Engine, service: TTSService, voiceName: String, speed: Float,
        normalized: String, chunks: [String], cleanText: String, output: SpeechOutput
    ) async throws {
        let startTime = Date()
        let (coreML, g2p) = try await engine.synthesizerAndPhonemizer(for: voiceName)
        Self.log.info("Voice preparation took \(Date().timeIntervalSince(startTime)) s")
        let totalUTF16 = cleanText.utf16.count
        #if os(iOS)
            await MainActor.run { trackAppActivity() }
            let hybridAllowed: (() -> Bool)? = { appIsActive.withLock { $0 } }
        #else
            let hybridAllowed: (() -> Bool)? = nil
        #endif

        let base = output.end
        var searchStartIndex = cleanText.startIndex
        var source = KokoroSource(text: cleanText, normalized: normalized)

        func write(_ audio: [Float], _ words: [TimedWord], _ end: Int) throws {
            let currentAudioTime = Double(output.frames) / SpeechOutput.sampleRate
            try output.append(audio)
            var tokens: [WordToken] = []
            let limit = output.stream == nil ? cleanText.endIndex : String.Index(utf16Offset: end, in: cleanText)
            for mark in words where !mark.text.isEmpty {
                let word = mark.text
                guard let range = Self.findRange(for: word, in: cleanText, startingAt: searchStartIndex, until: limit)
                else {
                    continue
                }
                var chapterRange = NSRange(range, in: cleanText)
                chapterRange.location += base
                tokens.append(
                    WordToken(
                        word: word, nsRange: chapterRange,
                        startTime: mark.start + currentAudioTime, endTime: mark.end + currentAudioTime))
                searchStartIndex = range.upperBound
            }
            if output.stream != nil { searchStartIndex = limit } else { reportProgress() }
            if !output.complete(to: base + end, words: tokens) { throw Filled() }
        }

        // After every model pass: a paragraph can hold hundreds of them (text without line breaks).
        func reportProgress() {
            guard totalUTF16 > 0 else { return }
            let done = Double(searchStartIndex.utf16Offset(in: cleanText)) / Double(totalUTF16)
            let elapsed = Date().timeIntervalSince(startTime)
            let remaining: TimeInterval? = done > 0 && done < 1 ? elapsed * (1 - done) / done : nil
            Task { @MainActor in
                // Updates may arrive out of order; progress only moves forward.
                service.synthesisReport?(done, remaining)
            }
        }

        struct Filled: Error {}
        do {
            for chunk in chunks {
                try Task.checkCancellation()
                try autoreleasepool {
                    let tokens = kokoroTokens(chunk, g2p: g2p)
                    let ends = output.stream == nil ? nil : try source.ends(in: chunk, tokens: tokens)
                    let words = tokens.enumerated().map { index, token in
                        TextChunk.Word(token.text, token.phonemes ?? "", token.whitespace, sourceEnd: ends?[index] ?? 0)
                    }
                    do {
                        try coreML.renderPasses(words, speed: speed, permitsHybrid: hybridAllowed, emit: write)
                    } catch TextChunk.Failure.noPhonemes {
                        // A line of symbols only, such as a "* * *" scene break: nothing to say.
                        Self.log.info("Skipped a paragraph without speakable words")
                    }
                }
            }
        } catch is Filled { return }
        guard output.frames > 0 || output.stream != nil else { throw TextChunk.Failure.noPhonemes }
        if output.stream != nil, output.end < base + totalUTF16 {
            _ = output.complete(to: base + totalUTF16, words: [])
        }
    }

    nonisolated private static func findRange(
        for word: String, in text: String, startingAt index: String.Index, until limit: String.Index
    )
        -> Range<String.Index>?
    {
        // 1. Try direct match first (fastest)
        if let range = text.range(
            of: word, options: [.caseInsensitive, .diacriticInsensitive], range: index..<limit)
        {
            return range
        }

        // 2. Try regex-based matching to account for smart quotes and hyphens
        let escapedWord = NSRegularExpression.escapedPattern(for: word)
        let pattern =
            escapedWord
            .replacingOccurrences(of: "'", with: "['’‘]")
            .replacingOccurrences(of: "\"", with: "[\"“”«»]")
            .replacingOccurrences(of: " ", with: "[\\s\\-]")

        if let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) {
            let searchRange = NSRange(index..<limit, in: text)
            if let match = regex.firstMatch(in: text, options: [], range: searchRange) {
                return Range(match.range, in: text)
            }
        }

        return nil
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

    /// G2P runs on one piece at a time, with cancellation checked between pieces. Pieces are
    /// paragraphs; a paragraph over `maxPiece` characters (text without line breaks) becomes
    /// groups of whole sentences. TextChunk splits each piece into model passes by phoneme count.
    nonisolated static func splitIntoParagraphs(_ text: String, maxPiece: Int = 2000) -> [String] {
        let paragraphs = text.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        guard !paragraphs.isEmpty else { return [text] }
        return paragraphs.flatMap { paragraph -> [String] in
            guard paragraph.count > maxPiece else { return [paragraph] }
            let tokenizer = NLTokenizer(unit: .sentence)
            tokenizer.string = paragraph
            var pieces: [String] = []
            var current = ""
            tokenizer.enumerateTokens(in: paragraph.startIndex..<paragraph.endIndex) { range, _ in
                for sentence in boundedSentence(String(paragraph[range]), maxPiece: maxPiece) {
                    if !current.isEmpty, current.count + sentence.count > maxPiece {
                        pieces.append(current.trimmingCharacters(in: .whitespaces))
                        current = ""
                    }
                    current += sentence  // A sentence token keeps its trailing space.
                }
                return true
            }
            if !current.isEmpty { pieces.append(current.trimmingCharacters(in: .whitespaces)) }
            return pieces.filter { !$0.isEmpty }
        }
    }

    /// A sentence over `maxPiece` characters (an unpunctuated transcript) in pieces of at most
    /// `maxPiece`: after the last clause mark followed by a space in the window's second half
    /// (so "1,000" and "12:30" stay whole), else at the last space, else (one word longer than
    /// the window) at the window's end. Linear in the sentence length.
    nonisolated static func boundedSentence(_ sentence: String, maxPiece: Int) -> [String] {
        var pieces: [String] = []
        var rest = Substring(sentence)
        while true {
            let window = rest.prefix(maxPiece)
            guard window.endIndex < rest.endIndex else { break }
            let half = window.index(window.startIndex, offsetBy: maxPiece / 2)
            var clause: Substring.Index?
            var index = window.endIndex
            while index > half {
                let mark = rest.index(before: index)
                if ",;:—–".contains(rest[mark]), rest[index].isWhitespace {
                    clause = index
                    break
                }
                index = mark
            }
            let cut =
                clause
                ?? window.lastIndex(where: \.isWhitespace).map { window.index(after: $0) }
                ?? window.endIndex
            pieces.append(String(rest[..<cut]))
            rest = rest[cut...]
        }
        if !rest.isEmpty { pieces.append(String(rest)) }
        return pieces
    }

    func saveAudio(samples: [Float], to url: URL) throws {
        let sampleRate = 24000.0
        let format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 1)!

        let audioFile = try AVAudioFile(forWriting: url, settings: format.settings)
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count))!
        buffer.frameLength = buffer.frameCapacity

        for i in 0..<samples.count {
            buffer.floatChannelData![0][i] = samples[i]
        }

        try audioFile.write(from: buffer)
    }

    nonisolated static func normalizeText(_ text: String) -> String {
        var normalized = text

        // 1. Replace smart quotes with straight ones
        let replacements = [
            "“": "\"", "”": "\"",
            "‘": "'", "’": "'",
            "«": "\"", "»": "\"",
        ]

        for (target, replacement) in replacements {
            normalized = normalized.replacingOccurrences(of: target, with: replacement)
        }

        // Separate 6a.m. or 3.47P.M. first so the initials rule sees a word boundary.
        normalized = normalized.replacingOccurrences(
            of: #"(\d)(?=(?:[ap]\.m\.|[AP]\.M\.)(?!\w))"#,
            with: "$1 ",
            options: .regularExpression
        )

        // Like xn-ptts, keep inner dots before lowercase letters (domains and
        // emails). Repair Done.Next and Done.123, but leave J.R.R., .5 and 3.14 intact.
        normalized = normalized.replacingOccurrences(
            of: #"""
                (?x)
                (
                    [!?](?=\w)
                  | (?<=\p{L})\.(?=\d)
                  | \.(?=\p{Lu})(?!\p{Lu}\.)
                  | (?<!\b\p{L})\.(?=\p{Lu}\.)
                )
                """#,
            with: "$1 ",
            options: .regularExpression
        )

        // Preserve compound boundaries until TextChunk can group the phonemes.
        return normalized.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

extension WordToken {
    // Helper to check if a range intersects with another (useful for tap detection later)
    func intersects(_ other: NSRange) -> Bool {
        NSIntersectionRange(nsRange, other).length > 0
    }
}
