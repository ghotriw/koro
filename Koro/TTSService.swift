import Foundation
import OSLog
import os
import NaturalLanguage
#if os(iOS)
import UIKit
#endif
@preconcurrency import AVFoundation
import CoreAI
import KoroKokoro
import MisakiKit
import MisakiCoreAIFallback
import SwiftData
import Combine
import ZIPFoundation
import AudioProcessing

/// Which engine speaks a voice: Phonon voice ids start with `phonon:`, every other id is Kokoro's.
nonisolated enum SpeechEngineKind: String, CaseIterable, Identifiable, Sendable {
    case kokoro, phonon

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
    /// Phonon's voices come from the bundled models without loading them.
    let phononVoices = PhononVoices.bundledVoices()
    private var initializationTask: Task<Void, Never>?

    @Published var isGenerating = false
    @Published var isReady = false
    @Published var progress: Float = 0.0
    @Published var estimatedTimeRemaining: TimeInterval? = nil
    @Published var availableVoices: [VoiceInfo] = []

    private var unloadTask: Task<Void, Never>?

    static let shared = TTSService()

    struct VoiceInfo: Identifiable, Hashable, Codable {
        let id: String
        let name: String
        let flag: String
        let genderEmoji: String

        var displayName: String {
            "\(flag) \(genderEmoji) \(name)"
        }
    }

    nonisolated static func kokoroPhonemizer(british: Bool, fallback: G2PFallback?) throws -> EnglishG2P {
        // System language assets can be unavailable in the host process.
        try EnglishG2P(british: british, tagger: .bundled, fallback: fallback)
    }

    private actor Engine {
        private let voices: Archive
        private var loadedVoice: (name: String, synth: CoreMLVoice, g2p: EnglishG2P)?
        nonisolated let voiceKeys: Set<String>

        init(voicesURL: URL) throws {
            let archive = try Archive(url: voicesURL, accessMode: .read)
            voices = archive
            voiceKeys = Set(archive.map(\.path).filter { $0.hasSuffix(".npy") })
        }

        func synthesizerAndPhonemizer(for name: String) async throws -> (CoreMLVoice, EnglishG2P) {
            if let loadedVoice, loadedVoice.name == name {
                return (loadedVoice.synth, loadedVoice.g2p)
            }
            // Match the existing idle timeout. Release the previous voice and
            // its model buffers before opening another one.
            loadedVoice = nil
            guard let config = Bundle.main.url(forResource: "config", withExtension: "json"),
                  let entry = voices[name] else { throw CocoaError(.fileNoSuchFile) }
            var data = Data()
            let checksum = try voices.extract(entry) { data.append($0) }
            guard checksum == entry.checksum else { throw CocoaError(.fileReadCorruptFile) }

            let british = name.hasPrefix("b")
            let fallback = try await CoreAIBartFallback(
                british: british, modelsDirectory: CoreMLVoice.pronunciationModels, options: .cpuOnly
            ) { error in
                TTSService.log.error("BART pronunciation failed: \(error.localizedDescription)")
            }
            let g2p = try TTSService.kokoroPhonemizer(british: british, fallback: fallback)
            let synth = try CoreMLVoice(voice: VoiceTable.decode(data), config: config)
            loadedVoice = (name, synth, g2p)
            return (synth, g2p)
        }
    }

    private let voiceMap: [String: (name: String, flag: String, gender: String)] = [
        "af_heart": ("Heart", "🇺🇸", "👩"),
        "af_alloy": ("Alloy", "🇺🇸", "👩"),
        "af_aoede": ("Aoede", "🇺🇸", "👩"),
        "af_bella": ("Bella", "🇺🇸", "👩"),
        "af_jessica": ("Jessica", "🇺🇸", "👩"),
        "af_kore": ("Kore", "🇺🇸", "👩"),
        "af_nicole": ("Nicole", "🇺🇸", "👩"),
        "af_nova": ("Nova", "🇺🇸", "👩"),
        "af_river": ("River", "🇺🇸", "👩"),
        "af_sky": ("Sky", "🇺🇸", "👩"),
        "am_adam": ("Adam", "🇺🇸", "👨"),
        "am_echo": ("Echo", "🇺🇸", "👨"),
        "am_eric": ("Eric", "🇺🇸", "👨"),
        "am_fenrir": ("Fenrir", "🇺🇸", "👨"),
        "am_liam": ("Liam", "🇺🇸", "👨"),
        "am_michael": ("Michael", "🇺🇸", "👨"),
        "am_onyx": ("Onyx", "🇺🇸", "👨"),
        "am_puck": ("Puck", "🇺🇸", "👨"),
        "am_santa": ("Santa", "🇺🇸", "👨"),
        "bf_alice": ("Alice", "🇬🇧", "👩"),
        "bf_emma": ("Emma", "🇬🇧", "👩"),
        "bf_isabella": ("Isabella", "🇬🇧", "👩"),
        "bf_lily": ("Lily", "🇬🇧", "👩"),
        "bm_daniel": ("Daniel", "🇬🇧", "👨"),
        "bm_fable": ("Fable", "🇬🇧", "👨"),
        "bm_george": ("George", "🇬🇧", "👨"),
        "bm_lewis": ("Lewis", "🇬🇧", "👨")
    ]

    private init() {
        // Engine is loaded on demand via prepareEngine() — call sites
        // (generation sheet onAppear, generateAudio()) trigger it explicitly.
    }

    func prepareEngine() async {
        unloadTask?.cancel()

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

        guard let voicesURL = Bundle.main.url(forResource: "voices", withExtension: "npz") else {
            Self.log.error("❌ Critical: voices.npz not found in bundle.")
            return
        }

        let engine: Engine
        do {
            engine = try await Task.detached(priority: .userInitiated) {
                try Engine(voicesURL: voicesURL)
            }.value
        } catch {
            Self.log.error("Cannot read Kokoro voices: \(error.localizedDescription)")
            initializationTask = nil
            return
        }
        // Switched to Phonon while Kokoro was loading: list its voices but don't hold its memory.
        let keepEngine = selectedEngine != .phonon || isGenerating
        if keepEngine {
            self.engine = engine
        }

        // Only generate availableVoices if they haven't been loaded yet
        if self.availableVoices.isEmpty {
            let rawVoiceKeys = engine.voiceKeys
                .map { $0.replacingOccurrences(of: ".npy", with: "") }

            self.availableVoices = rawVoiceKeys.map { id in
                if let mapped = voiceMap[id] {
                    return VoiceInfo(id: id, name: mapped.name, flag: mapped.flag, genderEmoji: mapped.gender)
                } else {
                    // Fallback for unknown voices
                    let components = id.split(separator: "_")
                    let name = components.last?.capitalized ?? id
                    let flag = id.hasPrefix("a") ? "🇺🇸" : (id.hasPrefix("b") ? "🇬🇧" : "👤")

                    // Detect gender from second character (f/m)
                    let genderEmoji: String
                    if id.count > 1 {
                        let genderChar = id[id.index(id.startIndex, offsetBy: 1)]
                        genderEmoji = genderChar == "f" ? "👩" : (genderChar == "m" ? "👨" : "👤")
                    } else {
                        genderEmoji = "👤"
                    }

                    return VoiceInfo(id: id, name: String(name), flag: flag, genderEmoji: genderEmoji)
                }
            }.sorted { $0.name < $1.name }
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
            isPreparingPhonon = true
            defer { isPreparingPhonon = phononLoadTask != nil }
            do {
                _ = try await loadedPhonon()
            } catch {
                Self.log.error("❌ Phonon failed to load: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    /// The voices the settings offer for `kind`. Kokoro's are known once it has loaded once.
    func voices(for kind: SpeechEngineKind) -> [VoiceInfo] {
        kind == .phonon ? phononVoices : availableVoices
    }

    /// Whether `voiceID`'s engine is still getting ready, so generation should wait.
    func isLoading(voice voiceID: String) -> Bool {
        let kind = SpeechEngineKind(voiceID: voiceID)
        return kind == .phonon ? isPreparingPhonon : availableVoices.isEmpty
    }

    // Voice choices survive idle unloading. Generation reloads the engine on demand.
    func canGenerate(voice voiceID: String) -> Bool {
        !isGenerating && !isLoading(voice: voiceID)
            && !voices(for: SpeechEngineKind(voiceID: voiceID)).isEmpty
    }

    /// The loaded Phonon engine, loading it once even when asked for concurrently.
    private func loadedPhonon() async throws -> PhononEngine {
        if let phononEngine { return phononEngine }
        let task = phononLoadTask ?? Task { try await PhononEngine.load() }
        phononLoadTask = task
        defer { phononLoadTask = nil }
        let loaded = try await task.value
        // Switched back to Kokoro while loading: keep memory for the engine in use.
        if selectedEngine == .kokoro && !isGenerating { return loaded }
        phononEngine = loaded
        return loaded
    }

    /// A load still in progress is left to finish: it sees the selected engine and drops its
    /// result, and choosing Kokoro again meanwhile joins it instead of starting a second load.
    private func unloadKokoro() {
        guard !isGenerating, isReady else { return }
        Self.log.info("🔁 Switching to Phonon: unloading Kokoro")
        engine = nil
        isReady = false
    }

    private func unloadPhonon() {
        guard !isGenerating, phononEngine != nil else { return }
        Self.log.info("🔁 Switching to Kokoro: unloading Phonon")
        phononEngine = nil
    }

    func generateAudio(for entry: Entry, voiceName: String, speed: Float) async throws {
        unloadTask?.cancel()
        isGenerating = true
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

        let rawText = entry.body
        let cleanText = MarkdownTextHelper.cleanText(from: rawText)
        // Prepare file for streaming
        let fileManager = FileManager.default
        let documentsURL = fileManager.urls(for: .documentDirectory, in: .userDomainMask)[0]

        // A new draft has no permanent SwiftData identifier yet. Reuse its path on regeneration.
        let draftName = "tts-\(entry.id.uuidString)"
        let usesDraftName = entry.modelContext == nil || entry.audioFileURL?.lastPathComponent == "\(draftName).m4a"
        let filename = usesDraftName ? draftName : String(entry.persistentModelID.hashValue)
        let finalAudioURL = documentsURL.appendingPathComponent("\(filename).m4a")
        let scratch = fileManager.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fileManager.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? fileManager.removeItem(at: scratch) }
        let tempAudioURL = scratch.appendingPathComponent("speech.caf")
        let stagedAudioURL = scratch.appendingPathComponent("speech.m4a")

        let allWordTokens: [WordToken]
        if let phononVoice = PhononVoices.name(fromVoiceID: voiceName) {
            allWordTokens = try await renderPhonon(
                voice: phononVoice, speed: Double(speed), cleanText: cleanText, tempAudioURL: tempAudioURL)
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

            let fullVoiceName = voiceName.hasSuffix(".npy") ? voiceName : "\(voiceName).npy"
            guard engine.voiceKeys.contains(fullVoiceName) else {
                Self.log.error("❌ Voice \(voiceName, privacy: .public) not found")
                throw CocoaError(.fileNoSuchFile)
            }

            let text = normalizeText(cleanText)

            // NLTokenizer and the sentence cuts walk the whole text: keep them off the main actor.
            let chunks = await Task.detached(priority: .userInitiated) { Self.splitIntoParagraphs(text) }.value
            Self.log.info("📝 Split text into \(chunks.count, privacy: .public) paragraphs")

            allWordTokens = try await Self.render(
                engine: engine, service: self, fullVoiceName: fullVoiceName, speed: speed,
                chunks: chunks, cleanText: cleanText, tempAudioURL: tempAudioURL
            )
        }

        // Check if temp file exists and has content
        if let attrs = try? fileManager.attributesOfItem(atPath: tempAudioURL.path),
           let size = attrs[.size] as? UInt64 {
            Self.log.info("📁 Temp CAF file size: \(size, privacy: .public) bytes")
            if size == 0 {
                throw NSError(domain: "TTSService", code: 5, userInfo: [NSLocalizedDescriptionKey: "Temp audio file is empty"])
            }
        }

        // Convert temporary CAF to final M4A using AVAssetWriter for precise control
        Self.log.info("📦 Compressing audio to M4A (64kbps)...")
        try Task.checkCancellation()
        try await convertToM4A(inputURL: tempAudioURL, outputURL: stagedAudioURL)
        let encodedTokens = try JSONEncoder().encode(allWordTokens)

        // Publish only after all cancellable work has succeeded.
        try Task.checkCancellation()
        if fileManager.fileExists(atPath: finalAudioURL.path) {
            _ = try fileManager.replaceItemAt(finalAudioURL, withItemAt: stagedAudioURL)
        } else {
            try fileManager.moveItem(at: stagedAudioURL, to: finalAudioURL)
        }

        entry.audioFileURL = finalAudioURL
        entry.importedAudio = false
        entry.tokens = encodedTokens
        // Sync metadata. fileSize and bodyHash are cheap; audioHash is computed off-main.
        if let attrs = try? fileManager.attributesOfItem(atPath: finalAudioURL.path) {
            entry.fileSize = attrs[.size] as? Int64
        }
        entry.bodyHash = FileHashing.sha256(string: entry.body)
        entry.markAsUpdated()

        // Audio SHA-256 streams a large file — push to background to avoid blocking UI
        Task { @MainActor in
            let hash = await Task.detached(priority: .utility) {
                try? FileHashing.sha256(url: finalAudioURL)
            }.value
            if let hash, entry.audioFileURL == finalAudioURL {
                entry.audioHash = hash
            }
        }

        progress = 1.0
    }

    /// Phonon takes the Markdown-cleaned text as it is; `speed` picks the nearest `PhononSpeed` step.
    private func renderPhonon(
        voice: String, speed: Double, cleanText: String, tempAudioURL: URL
    ) async throws -> [WordToken] {
        let phononEngine = try await loadedPhonon()
        try Task.checkCancellation()

        let totalChars = cleanText.count
        let startTime = Date()
        return try await phononEngine.render(
            voice: voice, durationDelta: PhononSpeed.durationDelta(for: speed), text: cleanText, to: tempAudioURL
        ) { charsDone in
            Task { @MainActor in
                self.reportProgress(charsDone: charsDone, totalChars: totalChars, since: startTime)
            }
        }
    }

    private func reportProgress(charsDone: Int, totalChars: Int, since startTime: Date) {
        guard isGenerating, totalChars > 0 else { return }
        progress = min(Float(charsDone) / Float(totalChars), 0.99)
        let timeElapsed = Date().timeIntervalSince(startTime)
        if charsDone > 0, timeElapsed > 0, charsDone < totalChars {
            let charsPerSecond = Double(charsDone) / timeElapsed
            estimatedTimeRemaining = Double(totalChars - charsDone) / charsPerSecond
        }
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
            center.addObserver(forName: UIApplication.willResignActiveNotification, object: nil, queue: .main) { _ in
                appIsActive.withLock { $0 = false }
            },
        ]
    }
    #endif

    private static func render(
        engine: isolated Engine, service: TTSService, fullVoiceName: String, speed: Float,
        chunks: [String], cleanText: String, tempAudioURL: URL
    ) async throws -> [WordToken] {
        let startTime = Date()
        let (coreML, g2p) = try await engine.synthesizerAndPhonemizer(for: fullVoiceName)
        Self.log.info("Voice preparation took \(Date().timeIntervalSince(startTime)) s")
        let totalUTF16 = cleanText.utf16.count
        #if os(iOS)
        await MainActor.run { trackAppActivity() }
        let hybridAllowed: (() -> Bool)? = { appIsActive.withLock { $0 } }
        #else
        let hybridAllowed: (() -> Bool)? = nil
        #endif

        var allWordTokens: [WordToken] = []
        var currentAudioTime: Double = 0
        var searchStartIndex = cleanText.startIndex

        let sampleRate = 24000.0
        let format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 1)!

        let audioFile = try AVAudioFile(forWriting: tempAudioURL, settings: format.settings)

        func write(_ audio: [Float], _ words: [TimedWord]) throws {
            // Write audio buffer immediately to disk
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(audio.count))!
            buffer.frameLength = buffer.frameCapacity
            for i in 0..<audio.count {
                buffer.floatChannelData![0][i] = audio[i]
            }
            try audioFile.write(from: buffer)
            for mark in words where !mark.text.isEmpty {
                let word = mark.text
                guard let range = Self.findRange(for: word, in: cleanText, startingAt: searchStartIndex) else {
                    continue
                }
                allWordTokens.append(WordToken(word: word, nsRange: NSRange(range, in: cleanText),
                    startTime: mark.start + currentAudioTime, endTime: mark.end + currentAudioTime))
                searchStartIndex = range.upperBound
            }
            currentAudioTime += Double(audio.count) / sampleRate
            reportProgress()
        }

        // After every model pass: a paragraph can hold hundreds of them (text without line breaks).
        func reportProgress() {
            guard totalUTF16 > 0 else { return }
            let done = Double(searchStartIndex.utf16Offset(in: cleanText)) / Double(totalUTF16)
            let elapsed = Date().timeIntervalSince(startTime)
            let remaining: TimeInterval? = done > 0 && done < 1 ? elapsed * (1 - done) / done : nil
            Task { @MainActor in
                // Updates may arrive out of order; progress only moves forward.
                guard Float(done) > service.progress else { return }
                service.progress = Float(done)
                if let remaining { service.estimatedTimeRemaining = remaining }
            }
        }

        for chunk in chunks {
            try Task.checkCancellation()
            try autoreleasepool {
                let (_, tokens) = g2p.phonemize(text: chunk)
                let words = tokens.map { TextChunk.Word($0.text, $0.phonemes ?? "", $0.whitespace) }
                do {
                    try coreML.render(words, speed: speed, permitsHybrid: hybridAllowed, emit: write)
                } catch TextChunk.Failure.noPhonemes {
                    // A line of symbols only, such as a "* * *" scene break: nothing to say.
                    Self.log.info("Skipped a paragraph without speakable words")
                }
            }
        }
        // Only text with nothing speakable at all is an error.
        guard currentAudioTime > 0 else { throw TextChunk.Failure.noPhonemes }
        Self.log.info("Kokoro rendered \(currentAudioTime) s of audio in \(Date().timeIntervalSince(startTime)) s")
        return allWordTokens
    }

    nonisolated private static func findRange(for word: String, in text: String, startingAt index: String.Index) -> Range<String.Index>? {
        // 1. Try direct match first (fastest)
        if let range = text.range(of: word, options: [.caseInsensitive, .diacriticInsensitive], range: index..<text.endIndex) {
            return range
        }

        // 2. Try regex-based matching to account for smart quotes and hyphens
        let escapedWord = NSRegularExpression.escapedPattern(for: word)
        let pattern = escapedWord
            .replacingOccurrences(of: "'", with: "['’‘]")
            .replacingOccurrences(of: "\"", with: "[\"“”«»]")
            .replacingOccurrences(of: " ", with: "[\\s\\-]")

        if let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) {
            let searchRange = NSRange(index..<text.endIndex, in: text)
            if let match = regex.firstMatch(in: text, options: [], range: searchRange) {
                return Range(match.range, in: text)
            }
        }

        return nil
    }

    private func convertToM4A(inputURL: URL, outputURL: URL) async throws {
        try await AudioConverter.convert(inputURL: inputURL, outputURL: outputURL, profile: .kokoroSpeech)
    }

    /// Frees the loaded engine after a minute of no generation, as after one.
    func scheduleIdleUnload() {
        guard !isGenerating else { return }
        scheduleUnload()
    }

    private func scheduleUnload() {
        unloadTask?.cancel()
        unloadTask = Task {
            try? await Task.sleep(nanoseconds: 60 * 1_000_000_000) // 1 minute
            if !Task.isCancelled {
                await unloadEngine()
            }
        }
    }

    func unloadEngine() async {
        guard (isReady || phononEngine != nil) && !isGenerating else { return }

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
            let cut = clause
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

    private func normalizeText(_ text: String) -> String {
        var normalized = text

        // 1. Replace smart quotes with straight ones
        let replacements = [
            "“": "\"", "”": "\"",
            "‘": "'", "’": "'",
            "«": "\"", "»": "\""
        ]

        for (target, replacement) in replacements {
            normalized = normalized.replacingOccurrences(of: target, with: replacement)
        }

        // 2. Ensure spacing after punctuation if it's followed by a letter
        let punctuationRegex = try? NSRegularExpression(pattern: "([.!?])(\\w)", options: [])
        normalized = punctuationRegex?.stringByReplacingMatches(
            in: normalized,
            options: [],
            range: NSRange(normalized.startIndex..., in: normalized),
            withTemplate: "$1 $2"
        ) ?? normalized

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
