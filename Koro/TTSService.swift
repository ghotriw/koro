import Foundation
import OSLog
#if os(iOS)
import UIKit
#endif
@preconcurrency import AVFoundation
import KokoroSwift
import MLX
import SwiftData
import Combine
import MLXUtilsLibrary
import AudioProcessing

@MainActor
final class TTSService: ObservableObject {
    nonisolated static let log = Logger(subsystem: "com.koro.tts", category: "generation")

    private var engine: Engine?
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

    private actor Engine {
        let kokoro: KokoroTTS
        let voices: [String: MLXArray]
        nonisolated let voiceKeys: Set<String>

        init(modelURL: URL, voicesURL: URL) {
            kokoro = KokoroTTS(modelPath: modelURL, g2p: .misaki)
            let loaded = NpyzReader.read(fileFromPath: voicesURL) ?? [:]
            voices = loaded
            voiceKeys = Set(loaded.keys)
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

        guard let modelURL = Bundle.main.url(forResource: "kokoro-v1_0", withExtension: "safetensors") else {
            Self.log.error("❌ Critical: kokoro-v1_0.safetensors not found in bundle.")
            return
        }

        guard let voicesURL = Bundle.main.url(forResource: "voices", withExtension: "npz") else {
            Self.log.error("❌ Critical: voices.npz not found in bundle.")
            return
        }

        let engine = await Task.detached(priority: .userInitiated) {
            Engine(modelURL: modelURL, voicesURL: voicesURL)
        }.value
        self.engine = engine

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

        self.isReady = true
        self.initializationTask = nil
        Self.log.info("✅ TTS Engine Ready with \(engine.voiceKeys.count, privacy: .public) voices.")
    }

    // Voice choices survive idle unloading. Generation reloads the engine on demand.
    var canGenerate: Bool { !isGenerating && !availableVoices.isEmpty }

    func generateAudio(for entry: Entry, voiceName: String, speed: Float) async throws {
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
            GPU.clearCache()
            scheduleUnload()
            #if os(iOS)
            UIApplication.shared.isIdleTimerDisabled = false
            if bgTask != .invalid {
                UIApplication.shared.endBackgroundTask(bgTask)
                bgTask = .invalid
            }
            #endif
        }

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

        let rawText = entry.body
        let cleanText = MarkdownTextHelper.cleanText(from: rawText)
        let text = normalizeText(cleanText)

        let chunks = splitIntoChunks(text, speed: speed)
        Self.log.info("📝 Split text into \(chunks.count, privacy: .public) chunks (speed: \(speed, privacy: .public))")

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

        let allWordTokens = try await Self.render(
            engine: engine, service: self, fullVoiceName: fullVoiceName, speed: speed,
            chunks: chunks, cleanText: cleanText, totalCharacters: text.count, tempAudioURL: tempAudioURL
        )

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

    private static func render(
        engine: isolated Engine, service: TTSService, fullVoiceName: String, speed: Float,
        chunks: [String], cleanText: String, totalCharacters: Int, tempAudioURL: URL
    ) async throws -> [WordToken] {
        guard let voiceArray = engine.voices[fullVoiceName] else {
            throw CocoaError(.fileNoSuchFile)
        }
        let totalChars = totalCharacters
        var charsDone = 0
        let startTime = Date()

        // Detect language based on voice ID prefix
        // a = American (enUS), b = British (enGB)
        let lang: Language = fullVoiceName.hasPrefix("b") ? .enGB : .enUS
        Self.log.info("🌐 Using language: \(lang == .enGB ? "British" : "American", privacy: .public)")

        var allWordTokens: [WordToken] = []
        var currentAudioTime: Double = 0
        var searchStartIndex = cleanText.startIndex

        let sampleRate = 24000.0
        let format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 1)!

        let audioFile = try AVAudioFile(forWriting: tempAudioURL, settings: format.settings)

        for (index, chunk) in chunks.enumerated() {
            try Task.checkCancellation()
            try autoreleasepool {
                Self.log.info("🔄 Starting chunk \(index + 1, privacy: .public)/\(chunks.count, privacy: .public) (length: \(chunk.count, privacy: .public) chars)")
                let (audio, mTokens) = try engine.kokoro.generateAudio(voice: voiceArray, language: lang, text: chunk, speed: speed)
                if let mTokens {
                    let phonemeTokenCount = mTokens.reduce(0) { $0 + ($1.phonemes?.count ?? 0) }
                    let modelTokenCount = phonemeTokenCount + 2 // + BOS/EOS
                    let charsPerToken = modelTokenCount > 0 ? Double(chunk.count) / Double(modelTokenCount) : 0
                    Self.log.info("   🔢 Chunk \(index + 1, privacy: .public): \(modelTokenCount, privacy: .public) phoneme tokens, \(mTokens.count, privacy: .public) words, \(String(format: "%.2f", charsPerToken), privacy: .public) chars/token")
                }

                // Write audio buffer immediately to disk
                let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(audio.count))!
                buffer.frameLength = buffer.frameCapacity
                for i in 0..<audio.count {
                    buffer.floatChannelData![0][i] = audio[i]
                }
                try audioFile.write(from: buffer)

                // Update tokens
                if let mTokens = mTokens {
                    for mToken in mTokens {
                        let word = mToken.text
                        guard !word.isEmpty else { continue }

                        if let range = TTSService.findRange(for: word, in: cleanText, startingAt: searchStartIndex) {
                            let nsRange = NSRange(range, in: cleanText)
                            allWordTokens.append(WordToken(
                                word: word,
                                nsRange: nsRange,
                                startTime: (mToken.start_ts ?? 0) + currentAudioTime,
                                endTime: (mToken.end_ts ?? 0) + currentAudioTime
                            ))
                            searchStartIndex = range.upperBound
                        }
                    }
                }
                charsDone += chunk.count
                currentAudioTime += Double(audio.count) / sampleRate
            }

            let timeElapsed = Date().timeIntervalSince(startTime)
            let progressValue = totalChars > 0 ? Float(charsDone) / Float(totalChars) : 0
            let remainingTime: TimeInterval?
            if charsDone > 0, timeElapsed > 0, charsDone < totalChars {
                let charsPerSecond = Double(charsDone) / timeElapsed
                remainingTime = Double(totalChars - charsDone) / charsPerSecond
            } else {
                remainingTime = nil
            }

            await MainActor.run {
                service.progress = progressValue
                if let remainingTime {
                    service.estimatedTimeRemaining = remainingTime
                }
            }
        }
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
        guard isReady && !isGenerating else { return }

        Self.log.info("🧹 Inactivity timeout: Unloading TTS Engine to free memory...")
        engine = nil
        isReady = false
        initializationTask = nil
        GPU.clearCache()
    }

    private func splitIntoChunks(_ text: String, speed: Float) -> [String] {
        // Dynamic chunk size based on speed. Slower speed = longer audio = more memory.
        let baseSize = UserDefaults.standard.object(forKey: "ttsBaseChunkSize") as? Int ?? 300
        let calculatedLimit = Int(Float(baseSize) * speed)

        // We cap the effective limit to a reasonable maximum to avoid exceeding the model's 510-token limit.
        // 500 characters is a safe upper bound for most sentences.
        let effectiveLimit = min(500, max(50, calculatedLimit))

        // Initial split by sentences OR newlines
        let pattern = "(?<=[.!?])\\s+|\\n+"
        let rawSentences = splitByRegex(pattern, in: text)

        // Subdivide any sentence that exceeds effectiveLimit
        var atomicUnits: [String] = []
        for sentence in rawSentences {
            atomicUnits.append(contentsOf: splitOversizedSentence(sentence, limit: effectiveLimit))
        }

        // Group atomic units into chunks without exceeding effectiveLimit
        var chunks: [String] = []
        var currentChunk = ""

        for unit in atomicUnits {
            let separatorLength = currentChunk.isEmpty ? 0 : 1
            if currentChunk.count + separatorLength + unit.count <= effectiveLimit {
                currentChunk += (currentChunk.isEmpty ? "" : " ") + unit
            } else {
                if !currentChunk.isEmpty {
                    chunks.append(currentChunk)
                }
                currentChunk = unit
            }
        }

        if !currentChunk.isEmpty {
            chunks.append(currentChunk)
        }

        return chunks.isEmpty ? [text] : chunks
    }

    private func splitByRegex(_ pattern: String, in text: String) -> [String] {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [text] }
        let range = NSRange(text.startIndex..., in: text)

        var parts: [String] = []
        var lastEnd = text.startIndex

        for match in regex.matches(in: text, range: range) {
            if let matchRange = Range(match.range, in: text) {
                let part = String(text[lastEnd..<matchRange.lowerBound]).trimmingCharacters(in: .whitespaces)
                if !part.isEmpty {
                    parts.append(part)
                }
                lastEnd = matchRange.upperBound
            }
        }

        let remaining = String(text[lastEnd...]).trimmingCharacters(in: .whitespaces)
        if !remaining.isEmpty {
            parts.append(remaining)
        }

        return parts.isEmpty ? [text] : parts
    }

    private func splitOversizedSentence(_ sentence: String, limit: Int) -> [String] {
        if sentence.count <= limit {
            return [sentence]
        }

        // Try splitting by major secondary punctuation (; : — –)
        let majorPunctuation = "(?<=[;:—–])\\s+"
        let subSentences = splitByRegex(majorPunctuation, in: sentence)
        if subSentences.count > 1 {
            return subSentences.flatMap { splitOversizedSentence($0, limit: limit) }
        }

        // Try splitting by comma
        let commaPunctuation = "(?<=[,])\\s+"
        let commaParts = splitByRegex(commaPunctuation, in: sentence)
        if commaParts.count > 1 {
            return commaParts.flatMap { splitOversizedSentence($0, limit: limit) }
        }

        // Fallback: split by words
        let words = sentence.components(separatedBy: .whitespaces).filter { !$0.isEmpty }
        var result: [String] = []
        var current = ""

        for word in words {
            if current.isEmpty {
                current = word
            } else if current.count + 1 + word.count <= limit {
                current += " " + word
            } else {
                result.append(current)
                current = word
            }
        }
        if !current.isEmpty {
            result.append(current)
        }

        return result.isEmpty ? [sentence] : result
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

        // 3. Remove hyphens from compound words (e.g., "living-room" -> "living room") to improve TTS
        let hyphenPattern = "(?<=\\p{L})-(?=\\p{L})"
        let hyphenRegex = try? NSRegularExpression(pattern: hyphenPattern, options: [])
        normalized = hyphenRegex?.stringByReplacingMatches(
            in: normalized,
            options: [],
            range: NSRange(normalized.startIndex..., in: normalized),
            withTemplate: " "
        ) ?? normalized

        return normalized.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

extension WordToken {
    // Helper to check if a range intersects with another (useful for tap detection later)
    func intersects(_ other: NSRange) -> Bool {
        NSIntersectionRange(nsRange, other).length > 0
    }
}
