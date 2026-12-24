import AudioProcessing
import BookImport
import Foundation
import KoroKokoro
import KoroLibrary
import MisakiKit
import OSLog
import os

#if os(iOS)
    import UIKit
#endif
#if canImport(CoreAI)  // absent from the iOS Simulator SDK
    import CoreAI
    import MisakiCoreAIFallback
#endif

/// Kokoro with one voice loaded, and how it speaks a text.
actor KokoroEngine {
    nonisolated let pack: URL
    private let compiledModelCache: URL
    private var loadedVoice: (name: String, synth: CoreMLVoice, g2p: EnglishG2P)?
    nonisolated let voiceKeys: Set<String>

    init(pack: URL, compiledModelCache: URL) {
        self.pack = pack
        self.compiledModelCache = compiledModelCache
        voiceKeys = Set(CoreMLVoice.voiceIDs(in: pack))
    }

    private func synthesizerAndPhonemizer(for name: String) async throws -> (CoreMLVoice, EnglishG2P) {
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
        let g2p = try KokoroText.phonemizer(british: british, fallback: fallback)
        let synth = try CoreMLVoice(
            voice: VoiceTable.decode(data), pack: pack,
            compiledModelCache: compiledModelCache)
        loadedVoice = (name, synth, g2p)
        return (synth, g2p)
    }

    /// Speaks `cleanText` into `output`, on `engine`.
    /// - Parameters:
    ///   - normalized: `cleanText` after `KokoroText.normalize`, and `chunks` its pieces.
    ///   - report: how much of the text is spoken, 0 to 1, and the time left if it is known.
    static func render(
        on engine: isolated KokoroEngine, voiceName: String, speed: Float,
        normalized: String, chunks: [String], cleanText: String, output: SpeechOutput,
        report: @escaping @MainActor (Double, TimeInterval?) -> Void
    ) async throws {
        let startTime = Date()
        let (coreML, g2p) = try await engine.synthesizerAndPhonemizer(for: voiceName)
        TTSService.log.info("Voice preparation took \(Date().timeIntervalSince(startTime)) s")
        let totalUTF16 = cleanText.utf16.count
        #if os(iOS)
            await Self.trackAppActivity()
            let hybridAllowed: (() -> Bool)? = { Self.appIsActive.withLock { $0 } }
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
                report(done, remaining)
            }
        }

        struct Filled: Error {}
        do {
            for chunk in chunks {
                try Task.checkCancellation()
                try autoreleasepool {
                    let tokens = KokoroText.tokens(chunk, g2p: g2p)
                    let ends = output.stream == nil ? nil : try source.ends(in: chunk, tokens: tokens)
                    let words = tokens.enumerated().map { index, token in
                        TextChunk.Word(token.text, token.phonemes ?? "", token.whitespace, sourceEnd: ends?[index] ?? 0)
                    }
                    do {
                        try coreML.renderPasses(words, speed: speed, permitsHybrid: hybridAllowed, emit: write)
                    } catch TextChunk.Failure.noPhonemes {
                        // A line of symbols only, such as a "* * *" scene break: nothing to say.
                        TTSService.log.info("Skipped a paragraph without speakable words")
                    }
                }
            }
        } catch is Filled { return }
        guard output.frames > 0 || output.stream != nil else { throw TextChunk.Failure.noPhonemes }
        if output.stream != nil, output.end < base + totalUTF16 {
            _ = output.complete(to: base + totalUTF16, words: [])
        }
    }

    #if os(iOS)
        /// Whether the app is active, readable off the main thread. The hybrid generator uses Metal,
        /// which iOS denies in the background, and one failure turns it off until relaunch.
        nonisolated private static let appIsActive = OSAllocatedUnfairLock(initialState: true)
        @MainActor private static var activityObservers: [NSObjectProtocol] = []

        @MainActor private static func trackAppActivity() {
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
}
