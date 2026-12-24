import Foundation
import KoroLibrary
import PhononTTS
import SpeechAlignmentCore

actor PhononEngine {
    private let phonon: Phonon

    private init(phonon: Phonon) {
        self.phonon = phonon
    }

    /// Loads the models of the installed pack in `directory`, compiling them on first use.
    /// Core ML keeps the compiled models beside the packages, so they go when the pack does.
    static func load(directory: URL) async throws -> PhononEngine {
        PhononEngine(phonon: try await Phonon.load(models: directory, language: .english))
    }

    /// Earlier builds shipped the models and copied them here; the downloaded pack replaces them.
    static func removeBundledCopy() {
        let copy = PhononModels.defaultDirectory.deletingLastPathComponent()
        if FileManager.default.fileExists(atPath: copy.path) {
            try? FileManager.default.removeItem(at: copy)
        }
    }

    func render(
        voice: String, durationDelta: Float, text: String, output: SpeechOutput,
        onProgress: @escaping @Sendable (Int) -> Void
    ) async throws {
        try await phonon.setVoice(voice)
        try await phonon.setDurationDelta(durationDelta)
        let groups = Groups(text: text, output: output)
        do {
            try await phonon.speakWithWordTimestamps(
                text,
                onAudio: { groups.append($0) },
                onWord: { onProgress(groups.append($0)) },
                onGroupEnd: { groups.complete($0) })
        } catch {
            try Task.checkCancellation()
            throw error
        }
        try Task.checkCancellation()
        try groups.finish()
    }

    /// Owned by one speak call. The native callbacks are serial and never outlive it.
    nonisolated final class Groups: @unchecked Sendable {
        private let text: String
        private let output: SpeechOutput
        private var bytes = 0
        private var start = 0.0
        private var words: [SynthesizedWord] = []
        private var characters = 0
        private var failure: Error?

        init(text: String, output: SpeechOutput) {
            self.text = text
            self.output = output
        }

        func append(_ chunk: [Float]) {
            guard failure == nil else { return }
            do { try output.append(chunk) } catch { failure = error }
        }

        func append(_ word: SpeechWordTimestamp) -> Int {
            words.append(SynthesizedWord(text: word.text, start: word.start, end: word.end))
            characters += word.text.count + 1
            return characters
        }

        func complete(_ range: Range<Int>) -> Bool {
            guard failure == nil else { return false }
            // Files retain the original interpolation across group boundaries.
            guard output.stream != nil else { return true }
            guard range.lowerBound == bytes, range.upperBound <= text.utf8.count,
                let lower = String.Index(text.utf8.index(text.utf8.startIndex, offsetBy: bytes), within: text),
                let upper = String.Index(
                    text.utf8.index(text.utf8.startIndex, offsetBy: range.upperBound), within: text)
            else {
                failure = CocoaError(.fileReadCorruptFile)
                return false
            }
            bytes = range.upperBound
            let piece = String(text[lower..<upper])
            let end = Double(output.frames) / Phonon.sampleRate
            let aligned = SynthesizedWordTiming.alignGroup(
                text: piece, offset: output.end, words: words, start: start, end: end)
            start = end
            words.removeAll(keepingCapacity: true)
            return output.complete(to: output.end + piece.utf16.count, words: aligned.map(Self.token))
        }

        func finish() throws {
            if let failure { throw failure }
            if output.stream == nil {
                let aligned = SynthesizedWordTiming.align(
                    text: text, words: words, duration: Double(output.frames) / Phonon.sampleRate)
                _ = output.complete(to: text.utf16.count, words: aligned.map(Self.token))
            }
        }

        private static func token(_ word: TimedTextWord) -> WordToken {
            WordToken(word: word.word, nsRange: word.range, startTime: word.start, endTime: word.end)
        }
    }
}
