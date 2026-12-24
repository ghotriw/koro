import AVFoundation
import ESpeakBridge
import Foundation
import Testing

@testable import ForcedAlignment
@testable import ForcedAlignmentESpeak

@Test func scalarPositionsBecomeUTF16RangesForWordsAndPhonemes() throws {
    let text = "🎧 Chapter One. Hello 🎧 world."
    let events = """
        1\t1\t1\t0\t
        7\t1\t0\t11\th
        1\t3\t7\t505\t
        1\t24\t5\t2367\t
        7\t24\t0\t2368\tw
        """
    let marks = try ESpeakSynthesizer.parseEvents(events, speechText: text)
    let display = text as NSString
    #expect(marks.words.map { display.substring(with: $0.range) } == ["🎧", "Chapter", "world"])
    #expect(marks.phonemes.map { display.substring(with: $0.range) } == ["🎧", "w"])
    #expect(marks.words[2].time == 2.367)
}

#if (os(iOS) || os(macOS)) && !targetEnvironment(macCatalyst)
    /// A synthesis blocks its thread, also while it waits for another one. A machine with few cores has few shared
    /// threads, and the tests themselves would find none to cancel from. So the tests run one at a time, and the
    /// syntheses they cancel run on threads of their own.
    private final class OwnThreads: TaskExecutor {
        private let queue = DispatchQueue(label: "ForcedAlignmentESpeakTests", attributes: .concurrent)

        func enqueue(_ job: consuming ExecutorJob) {
            let job = UnownedJob(job)
            queue.async { job.runSynchronously(on: self.asUnownedTaskExecutor()) }
        }
    }

    private final class Steps: @unchecked Sendable {
        private let lock = NSLock()
        private var list: [AlignmentProgress] = []
        func add(_ step: AlignmentProgress) { lock.withLock { list.append(step) } }
        var all: [AlignmentProgress] { lock.withLock { list } }
    }

    @Suite(.serialized) struct ESpeakSynthesisTests {
        private let threads = OwnThreads()

        @Test func synthesisRecoversAfterCancellationAndMarksUnicodeWords() async throws {
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: folder) }

            let pending = Task.detached(executorPreference: threads) {
                _ = try ESpeakSynthesizer().speak(
                    String(repeating: "A longer text for cancellation. ", count: 2000), in: folder)
            }
            let started = try await synthesisStarts(in: folder)
            pending.cancel()
            await #expect(throws: CancellationError.self) { try await pending.value }

            #expect(started)

            let text = "Hello 🎧 café world."
            let reference = try ESpeakSynthesizer().speak(text, in: folder)
            let audio = try Data(contentsOf: reference.audio)
            #expect(audio.starts(with: "RIFF".utf8))
            #expect(audio.dropFirst(44).contains { $0 != 0 })
            let words = reference.words
            #expect(words.last?.range == (text as NSString).range(of: "world"))
            #expect(words.count >= 3)
            #expect(zip(words, words.dropFirst()).allSatisfy { $0.time <= $1.time })
            #expect(!reference.phonemes.isEmpty)
        }

        private func text(of message: [CChar]) -> String {
            String(decoding: message.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
        }

        /// Waits until eSpeak-NG writes sound to the reference in the folder.
        private func synthesisStarts(in folder: URL) async throws -> Bool {
            let wav = folder.appendingPathComponent("reference.wav")
            for _ in 0..<5000 {
                let attributes = try? FileManager.default.attributesOfItem(atPath: wav.path)
                if let size = attributes?[.size] as? NSNumber, size.intValue > 44 { return true }
                try await Task.sleep(for: .milliseconds(2))
            }
            return false
        }

        @Test func aCancelledSynthesisStopsWaitingAndLeavesTheRunningOneAlone() async throws {
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            let running = folder.appendingPathComponent("running")
            let waiting = folder.appendingPathComponent("waiting")
            for url in [running, waiting] {
                try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            }
            defer { try? FileManager.default.removeItem(at: folder) }

            let first = Task.detached(executorPreference: threads) {
                try ESpeakSynthesizer().speak(
                    String(repeating: "A longer text that keeps speaking. ", count: 2000), in: running
                ).words.count
            }
            #expect(try await synthesisStarts(in: running))
            let finished = Task.detached { () -> ContinuousClock.Instant in
                _ = try await first.value
                return .now
            }

            let second = Task.detached(executorPreference: threads) {
                _ = try ESpeakSynthesizer().speak("This one waits.", in: waiting)
            }
            try await Task.sleep(for: .milliseconds(30))
            second.cancel()
            await #expect(throws: CancellationError.self) { try await second.value }
            let stopped = ContinuousClock.now

            #expect(try await first.value >= 12000)
            #expect(try await finished.value > stopped)
        }

        @Test func cancellingStopsALongSynthesisAtOnce() async throws {
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: folder) }

            let text = String(repeating: "A longer text for cancellation. ", count: 20000)
            let pending = Task.detached(executorPreference: threads) {
                _ = try ESpeakSynthesizer().speak(text, in: folder)
            }
            #expect(try await synthesisStarts(in: folder))
            let cancelled = ContinuousClock.now
            pending.cancel()
            await #expect(throws: CancellationError.self) { try await pending.value }
            #expect(ContinuousClock.now - cancelled < .seconds(5))
        }

        private func speech(of text: String, in folder: URL) throws -> (AlignmentText, ReferenceSpeech) {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let text = try AlignmentText(text)
            return (text, try ESpeakSynthesizer().speak(text.spokenText, in: folder))
        }

        private struct Recognizer: SpeechRecognizer {
            let hear:
                @Sendable (_ audio: URL, _ progress: @escaping @Sendable (RecognitionProgress) -> Void) async throws ->
                    [HeardWord]

            func recognize(
                _ audio: URL, progress: @escaping @Sendable (RecognitionProgress) -> Void
            ) async throws -> [HeardWord] { try await hear(audio, progress) }
        }

        private let sentence = "The old lighthouse keeper climbed the stairs. Then he lit the great lamp and waited."

        private func align(
            in folder: URL, recognizer: Recognizer?, onEvent: AlignmentEventHandler? = nil,
            progress: @escaping @Sendable (AlignmentProgress) -> Void = { _ in }
        ) async throws -> Alignment {
            let recording = try speech(of: sentence, in: folder.appendingPathComponent("recording")).1
            var aligner = ForcedAligner(reference: ESpeakSynthesizer(), recognizer: recognizer)
            aligner.temporaryDirectory = folder.appendingPathComponent("temporary")
            aligner.onEvent = onEvent
            return try await aligner.align(audio: recording.audio, text: sentence, progress: progress)
        }

        @Test func everyWordOfTheTextGetsItsPlaceAndTimeAndNoFileIsLeft() async throws {
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: folder) }
            let steps = Steps()
            let result = try await align(in: folder, recognizer: nil, progress: { steps.add($0) })
            let aligned = result.words
            guard case .notRequested = result.recognition else {
                Issue.record("\(result.recognition)")
                return
            }
            #expect(aligned.map(\.text) == words(sentence).map(\.text))
            #expect(aligned.allSatisfy { Range($0.range, in: sentence).map { String(sentence[$0]) } == $0.text })
            #expect(aligned.allSatisfy { $0.start < $0.end })
            #expect(zip(aligned, aligned.dropFirst()).allSatisfy { $0.start < $1.start })
            // The recording is the reference: every word lies where the voice said it.
            let truth = try speech(of: sentence, in: folder.appendingPathComponent("recording")).1.words
            for word in aligned where !word.isEstimated {
                let mark = try #require(truth.first { NSLocationInRange($0.range.location, word.range) })
                #expect(abs(word.start - mark.time) < 0.1, "\(word.text)")
            }
            var starts: [AlignmentProgress] = []
            for step in steps.all {
                switch step {
                case .searching(let share), .refining(let share):
                    #expect((0...1).contains(share))
                    if share == 0, starts.last != step { starts.append(step) }
                default: starts.append(step)
                }
            }
            #expect(
                starts == [
                    .synthesizingReference, .analyzingReference, .analyzingRecording, .searching(0), .refining(0),
                ])
            let left = try FileManager.default.contentsOfDirectory(
                atPath: folder.appendingPathComponent("temporary").path)
            #expect(left.isEmpty)
        }

        @Test func aTextWithoutWordsIsRefusedBeforeAnythingIsSpoken() async {
            let steps = Steps()
            await #expect(throws: AlignmentError.noWords) {
                try await ForcedAligner(reference: ESpeakSynthesizer()).align(
                    audio: URL(fileURLWithPath: "/nowhere"), text: "🎧 …"
                ) { steps.add($0) }
            }
            #expect(steps.all.isEmpty)
        }

        @Test func aRecognizerThatFailsLeavesTheSoundToDecide() async throws {
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: folder) }
            let alone = try await align(in: folder, recognizer: nil).words
            let failed = try await align(
                in: folder, recognizer: Recognizer { _, _ in throw CocoaError(.featureUnsupported) })
            // The first synthesis of a process sounds a little different from the next, which moves a word by a frame.
            guard case .failed(let error) = failed.recognition else {
                Issue.record("\(failed.recognition)")
                return
            }
            #expect((error as? CocoaError)?.code == .featureUnsupported)
            #expect(failed.words.count == alone.count)
            #expect(zip(failed.words, alone).allSatisfy { abs($0.start - $1.start) < 0.02 })
        }

        @Test func theWordsOfTheRecognizerAreUsed() async throws {
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: folder) }
            let (messages, continuation) = AsyncStream.makeStream(of: String.self)
            let recognizer = Recognizer { _, progress in
                // What does not go further is not shown.
                for share in [0.5, 0.4, 0.5, 1] { progress(.listening(share)) }
                return "The old lighthouse keeper climbed the stairs Then he lit the great lamp and waited"
                    .split(separator: " ").enumerated().map {
                        HeardWord(text: String($0.element), start: Double($0.offset) * 0.3, end: 6)
                    }
            }
            let result = try await align(in: folder, recognizer: recognizer) {
                if case .diagnostic(let message) = $0, message.hasPrefix("[heard]") { continuation.yield(message) }
            } progress: {
                if case .recognizing(let share) = $0 { continuation.yield("\(share)") }
            }
            guard case .used(matched: 1) = result.recognition else {
                Issue.record("\(result.recognition)")
                return
            }
            continuation.finish()
            let seen = await messages.reduce(into: []) { $0.append($1) }
            // The recognizer may be done before anyone waits for it: then only its last share is shown.
            #expect(seen.last == "[heard] 100 % of the text, 15 anchors")
            #expect([["listening(1.0)"], ["listening(0.5)", "listening(1.0)"]].contains(Array(seen.dropLast())))
        }

        @Test(arguments: ["", "nothing of this is in the text at all", "The old lighthouse and then something else"])
        func aRecognizerThatHearsAnotherTextIsReported(heard: String) async throws {
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: folder) }
            let words = heard.split(separator: " ").enumerated().map {
                HeardWord(text: String($0.element), start: Double($0.offset) * 0.3, end: Double($0.offset) * 0.3 + 0.3)
            }
            let result = try await align(in: folder, recognizer: Recognizer { _, _ in words })
            guard case .notMatched(let share) = result.recognition else {
                Issue.record("\(result.recognition)")
                return
            }
            #expect(share < 0.3 && !result.recognition.isUsed)
            #expect(result.words.count == 15)
        }

        private struct Voice: ReferenceSynthesizer {
            let speech: ReferenceSpeech
            func synthesize(_ text: String, in directory: URL) async throws -> ReferenceSpeech { speech }
        }

        /// What a voice of another developer may give: the app must neither stop nor get a wrong result.
        @Test func marksThatCannotBeRightAreRefused() async throws {
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: folder) }
            let good = try speech(of: sentence, in: folder).1
            let empty = folder.appendingPathComponent("empty.wav")
            let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 16000, channels: 1))
            _ = try AVAudioFile(forWriting: empty, settings: format.settings)

            func words(_ change: (WordMark) -> WordMark) -> ReferenceSpeech {
                ReferenceSpeech(audio: good.audio, words: good.words.map(change), phonemes: good.phonemes)
            }
            var wrong = [Double.nan, .infinity, -.infinity, 1e300, -5, 9999].flatMap { time in
                [
                    words { WordMark(range: $0.range, time: time) },
                    ReferenceSpeech(
                        audio: good.audio, words: good.words,
                        phonemes: good.phonemes.map { PhonemeMark(range: $0.range, time: time, symbol: $0.symbol) }),
                ]
            }
            wrong += [
                NSRange(location: NSNotFound, length: 0), NSRange(location: -1, length: 1),
                NSRange(location: 0, length: .max), NSRange(location: 5, length: -1), NSRange(location: 900, length: 1),
            ].map { range in words { WordMark(range: range, time: $0.time) } }
            wrong.append(ReferenceSpeech(audio: good.audio, words: good.words.reversed()))
            wrong.append(ReferenceSpeech(audio: empty, words: good.words))
            for speech in wrong {
                let error = await #expect(throws: AlignmentError.self) {
                    try await ForcedAligner(reference: Voice(speech: speech)).align(audio: good.audio, text: sentence)
                }
                guard case .invalidReference = error else {
                    Issue.record("\(String(describing: error))")
                    continue
                }
            }
            await #expect(throws: AlignmentError.invalidInput("The recording is empty.")) {
                try await ForcedAligner(reference: Voice(speech: good)).align(audio: empty, text: sentence)
            }
        }

        @Test func ignoredTimesMayLiePastTheEndOfTheRecordingButNotBeforeItsStart() async throws {
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: folder) }
            let good = try speech(of: sentence, in: folder).1
            let aligner = ForcedAligner(reference: Voice(speech: good))
            let half = try await aligner.align(audio: good.audio, text: sentence, ignoring: [2..<100]).words
            for end in [1e300, .infinity] {
                #expect(
                    try await aligner.align(audio: good.audio, text: sentence, ignoring: [2..<end]).words == half)
            }
            #expect(
                try await aligner.align(audio: good.audio, text: sentence, ignoring: [1e300..<Double.infinity]).words
                    == aligner.align(audio: good.audio, text: sentence).words)
            for range in [-1..<1.0, 1..<1.0, -.infinity..<1] {
                await #expect(throws: AlignmentError.self) {
                    try await aligner.align(audio: good.audio, text: sentence, ignoring: [range])
                }
            }
        }

        @Test func cancellingStopsTheRecognizerToo() async throws {
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: folder) }
            let (started, continuation) = AsyncStream.makeStream(of: Void.self)
            let task = Task {
                // Also when it fails before the recognizer starts, so that the test does not wait for ever.
                defer { continuation.finish() }
                return try await align(
                    in: folder,
                    recognizer: Recognizer { _, _ in
                        continuation.yield()
                        try await Task.sleep(for: .seconds(60))
                        return []
                    })
            }
            for await _ in started { break }
            let began = ContinuousClock.now
            task.cancel()
            await #expect(throws: CancellationError.self) { try await task.value }
            #expect(ContinuousClock.now - began < .seconds(20))
        }

        /// The recording says a passage the text does not have.
        @Test func heardWordsLeadPastSpeechMissingFromTheText() throws {
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: folder) }
            let first = "The old lighthouse keeper climbed the stairs every evening before sunset."
            let extra = String(
                repeating: "Our sponsor sells many fine blankets and pillows for the whole family. ", count: 5)
            let last = "Then he lit the great lamp and watched the ships pass until morning."
            let (_, recording) = try speech(of: "\(first) \(extra) \(last)", in: folder.appendingPathComponent("a"))
            let (text, reference) = try speech(of: "\(first) \(last)", in: folder.appendingPathComponent("b"))
            let said = "\(first) \(extra) \(last)" as NSString
            // From one word event to the next; eSpeak-NG reports none for some short words.
            let marks = recording.words
            let heard = zip(marks, marks.dropFirst()).map { mark, next in
                let range = NSRange(
                    location: mark.range.location, length: next.range.location - mark.range.location)
                return HeardWord(text: said.substring(with: range), start: mark.time, end: next.time)
            }
            let result = try PreparedAlignment(
                sourceAudioURL: recording.audio, referenceAudioURL: reference.audio, text: text,
                wordMarks: reference.words, phonemeMarks: reference.phonemes
            ).align(heardWords: heard)
            let start = try #require(result.tokens.first { $0.word == "Then" }).startTime
            let truth = try #require(marks.first { $0.range.location == said.range(of: "Then").location }).time
            #expect(abs(start - truth) < 0.2)
        }

        @Test(arguments: [
            "Все люди рождаются свободными и равными в своём достоинстве и правах.",
            "כל בני האדם נולדו בני חורין ושווים בערכם ובזכויותיהם.",
            "يولد جميع الناس أحرارًا متساوين في الكرامة والحقوق.",
            "人人生而自由，在尊严和权利上一律平等。他们赋有理性和良心，并应以兄弟关系的精神相对待。",
        ])
        func aTextTheVoiceSpellsOutIsRefused(text: String) throws {
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: folder) }
            let (text, reference) = try speech(of: text, in: folder)
            #expect(throws: AlignmentError.spelledOutText) {
                try PreparedAlignment(
                    sourceAudioURL: reference.audio, referenceAudioURL: reference.audio, text: text,
                    wordMarks: reference.words, phonemeMarks: reference.phonemes)
            }
        }

        @Test(arguments: [
            "In 1984, 1985 and 1986 the BBC paid $1,234,567.89 to 7654321 viewers.",
            "Write to first.last@mail.example.com or see https://www.example.co.uk/page-7.html today.",
            "Natasha said «Привет» and wrote 東京 on the wall before the train left for the old town.",
            "Tous les êtres humains naissent libres et égaux en dignité et en droits.",
        ])
        func numbersAddressesAndForeignWordsAreNotSpelledOut(text: String) throws {
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: folder) }
            let (text, reference) = try speech(of: text, in: folder)
            let spoken = words(text.spokenText)
            #expect(reference.words.count >= Int(Double(spoken.count) * 0.8))
            #expect(!isSpelledOut(spoken, wordMarks: reference.words))
        }

        /// The path is longer than 200 bytes in DerivedData, in LiveContainer and for an app opened from quarantine.
        @Test func speechDataIsFoundUnderALongPath() throws {
            let framework = try #require(Bundle(identifier: "com.kokoro.espeakng"))
            let data = try #require(framework.url(forResource: "espeak-ng-data", withExtension: "bundle"))
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            let nested = folder.appendingPathComponent(String(repeating: "d", count: 200))
                .appendingPathComponent(String(repeating: "e", count: 200))
            try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: folder) }
            let link = nested.appendingPathComponent("espeak-ng-data.bundle")
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: data)

            var message = [CChar](repeating: 0, count: 256)
            let result = forced_alignment_espeak_synthesize(
                "Hello", "en-us", link.path, folder.appendingPathComponent("reference.wav").path,
                folder.appendingPathComponent("events.tsv").path, nil, nil, &message, message.count)
            #expect(result == 0, "\(text(of: message))")
        }

        /// eSpeak-NG keeps the sample rate of an earlier run, which must not hide the error.
        @Test func missingSpeechDataIsAnErrorBetweenWorkingSyntheses() throws {
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            let empty = folder.appendingPathComponent("espeak-ng-data.bundle")
            try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: folder) }

            for _ in 0..<2 {
                let reference = try ESpeakSynthesizer().speak("Hello world.", in: folder)
                #expect(!reference.words.isEmpty)

                var message = [CChar](repeating: 0, count: 256)
                let result = forced_alignment_espeak_synthesize(
                    "Hello", "en-us", empty.path, folder.appendingPathComponent("missing.wav").path,
                    folder.appendingPathComponent("missing.tsv").path, nil, nil, &message, message.count)
                #expect(result != 0)
                #expect(text(of: message) == "eSpeak-NG initialization failed")
            }
        }
    }
#endif
