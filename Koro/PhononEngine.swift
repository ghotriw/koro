@preconcurrency import AVFoundation
import Foundation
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

    /// Speaks `text` into a CAF file at `url` and returns a token for each of its words.
    /// `onProgress` receives the number of characters spoken so far, on a background thread.
    func render(
        voice: String, durationDelta: Float, text: String, to url: URL,
        onProgress: @escaping @Sendable (Int) -> Void
    ) async throws -> [WordToken] {
        try await phonon.setVoice(voice)
        try await phonon.setDurationDelta(durationDelta)
        let output = try Output(url: url)

        do {
            try await phonon.speakWithWordTimestamps(
                text,
                onAudio: { output.append($0) },
                onWord: { onProgress(output.append($0)) })
        } catch {
            // Stopping mid-way can surface as an engine error; report it as the cancellation it is.
            try Task.checkCancellation()
            throw error
        }
        try Task.checkCancellation()

        let speech = try output.finish()
        return SynthesizedWordTiming.align(
            text: text, words: speech.words, duration: Double(speech.samples) / Phonon.sampleRate
        ).map {
            WordToken(word: $0.word, nsRange: $0.range, startTime: $0.start, endTime: $0.end)
        }
    }

    /// Collects what Phonon's callbacks deliver from its background thread.
    private nonisolated final class Output: @unchecked Sendable {
        private let lock = NSLock()
        private let format = AVAudioFormat(standardFormatWithSampleRate: Phonon.sampleRate, channels: 1)!
        private var file: AVAudioFile?
        private var samples = 0
        private var words: [SynthesizedWord] = []
        private var characters = 0
        private var writeError: Error?

        init(url: URL) throws {
            file = try AVAudioFile(forWriting: url, settings: format.settings)
        }

        func append(_ chunk: [Float]) {
            lock.withLock {
                guard writeError == nil, let file, !chunk.isEmpty else { return }
                let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(chunk.count))!
                buffer.frameLength = buffer.frameCapacity
                chunk.withUnsafeBufferPointer {
                    buffer.floatChannelData![0].update(from: $0.baseAddress!, count: $0.count)
                }
                do {
                    try file.write(from: buffer)
                    samples += chunk.count
                } catch {
                    writeError = error
                }
            }
        }

        /// Returns the number of characters covered by the words received so far.
        func append(_ word: SpeechWordTimestamp) -> Int {
            lock.withLock {
                words.append(SynthesizedWord(text: word.text, start: word.start, end: word.end))
                characters += word.text.count + 1
                return characters
            }
        }

        /// Closes the file and returns what was spoken.
        func finish() throws -> (words: [SynthesizedWord], samples: Int) {
            try lock.withLock {
                file = nil
                if let writeError { throw writeError }
                return (words, samples)
            }
        }
    }
}
