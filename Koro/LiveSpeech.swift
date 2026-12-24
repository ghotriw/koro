import BookImport
import Foundation
import KoroLibrary
import NaturalLanguage
import Observation

/// One chapter's in-memory playback. Each Play owns a fresh SpeechWork request,
/// independent of any persistent job for the same entry.
@MainActor
@Observable
final class LiveSpeech {
    /// When the file arrives, a tapped first word starts at its timing even if its text offset is zero.
    var tappedWord = false

    typealias Synthesize = @MainActor (String, SpeechStart, BookSpeechSettings, SpeechStream) async throws -> Int
    /// For a session that is given nothing to speak with.
    static let noSynthesizer: Synthesize = { _, _, _, _ in throw Failure.noSynthesizer }

    let settings: BookSpeechSettings
    let player: SpeechPlayer
    let text: String
    let length: Int
    private let start: Int
    private let synthesize: Synthesize
    private var producer: Task<Void, Never>?
    private var ticker: Task<Void, Never>?
    private var refill: AsyncStream<Void>.Continuation?
    private var fillPending = false
    private var finished = false
    private(set) var key = UUID()
    private(set) var offset: Int

    private(set) var activeRange: NSRange?

    var buffer: SpeechBuffer { player.buffer }
    var startsWithChapter: Bool { start == 0 }

    init(text: String, offset: Int, settings: BookSpeechSettings, synthesize: @escaping Synthesize) throws {
        self.text = text
        length = text.utf16.count
        start = (0..<length).contains(offset) ? offset : 0
        // A synced end remains the displayed and saved place until Play restarts the chapter.
        self.offset = offset == length ? length : start
        // The word the speech starts at, until it is heard.
        activeRange = start > 0 ? Self.wordRange(near: start, in: text) : nil
        self.settings = settings
        self.synthesize = synthesize
        player = try SpeechPlayer(buffer: SpeechBuffer(waitForWord: start == 0 ? nil : start))
    }

    func play(work: SpeechWork, tick: @escaping () -> Void, failed: @escaping @MainActor @Sendable (Error) -> Void) {
        if offset == length { offset = start }
        if producer == nil { prepare(work: work, failed: failed) }
        ticker = Task {
            while !Task.isCancelled {
                tick()
                try? await Task.sleep(for: .milliseconds(40))
            }
        }
    }

    /// A prepared chapter owns a producer but has no playback clock until promoted.
    func prepare(work: SpeechWork, failed: @escaping @MainActor @Sendable (Error) -> Void) {
        key = UUID()
        let request = SpeechWork.Request(key: key, kind: .generate, priority: .listen, engine: settings.engine)
        let (events, signal) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        refill = signal
        // Pause can race the producer returning after its final callback.
        finished = buffer.continuation == length
        fillPending = false
        requestFillIfNeeded()
        producer = Task { [weak self] in
            do {
                try await work.run(request) { _ in
                    // Keep the slot even with a full buffer. A batch job would
                    // otherwise lose its work at every refill.
                    for await _ in events {
                        try Task.checkCancellation()
                        guard let self else { return }
                        try await self.fill(key: request.key, failed: failed)
                        guard self.key == request.key else { return }
                        self.fillPending = false
                    }
                }
            } catch {
                if !Task.isCancelled, self?.key == request.key { failed(error) }
            }
        }
    }

    var remainingTime: TimeInterval? {
        guard finished else { return nil }
        let lead = buffer.lead
        return lead.seconds / lead.rate
    }

    /// All of this chapter is committed. Let the next producer take the listen slot.
    func yieldToNextChapter() {
        guard finished else { return }
        refill?.finish()
        refill = nil
        producer = nil
    }

    /// If a prepared successor was discarded, hold listen priority again until pause or end.
    func reclaimIfNeeded(work: SpeechWork) {
        guard finished, producer == nil, ticker != nil else { return }
        prepare(work: work) { _ in
            // All PCM is committed. Losing the reservation cannot affect playback.
        }
    }

    private func requestFillIfNeeded() {
        guard !finished, !fillPending, buffer.lead.needsRefill else { return }
        fillPending = true
        refill?.yield()
    }

    private func fill(key: UUID, failed: @escaping @MainActor @Sendable (Error) -> Void) async throws {
        guard self.key == key, !finished,
            let stream = buffer.beginFill(onOverflow: { [weak self] in
                Task { @MainActor in
                    guard self?.key == key else { return }
                    failed(Failure.missingBoundary)
                }
            })
        else { return }
        let previous = buffer.continuation
        let end = try await synthesize(text, previous.map(SpeechStart.resume) ?? .word(start), settings, stream)
        try Task.checkCancellation()
        guard self.key == key else { return }
        buffer.endFill()
        // A rate change can make a requested refill unnecessary before TTS starts.
        if end == previous && !buffer.lead.needsRefill { return }
        guard end > (previous ?? -1), end == buffer.continuation else { throw Failure.missingBoundary }
        finished = end >= length
    }

    enum Failure: Error { case missingBoundary, noSynthesizer }

    /// Returns true once the last committed frame has played.
    func tick() throws -> Bool {
        try player.tick()
        let frame = buffer.position
        updateWord()
        requestFillIfNeeded()
        return finished && !player.playing && frame >= buffer.available.upperBound
    }

    private func updateWord() {
        let range = buffer.word(at: buffer.position)?.nsRange
        if range != activeRange { activeRange = range }
        if let range, offset != range.location { offset = range.location }
    }

    func wordOffset(near proposed: Int) -> Int { Self.wordOffset(near: proposed, in: text) }

    static func wordOffset(near proposed: Int, in text: String) -> Int {
        proposed > 0 ? wordRange(near: proposed, in: text)?.location ?? 0 : 0
    }

    private static func wordRange(near proposed: Int, in text: String) -> NSRange? {
        let length = text.utf16.count
        guard length > 0 else { return nil }
        let position = min(max(proposed, 0), length - 1)
        let character = (text as NSString).rangeOfComposedCharacterSequence(at: position)
        var index = String.Index(utf16Offset: character.location, in: text)
        let tokenizer = NLTokenizer(unit: .word)
        tokenizer.string = text
        // Slider positions can land inside a separator or a paragraph break.
        // Seek to the next word, or the last word for trailing punctuation.
        while index < text.endIndex {
            let range = tokenizer.tokenRange(at: index)
            if !range.isEmpty { return NSRange(range, in: text) }
            text.formIndex(after: &index)
        }
        while index > text.startIndex {
            text.formIndex(before: &index)
            let range = tokenizer.tokenRange(at: index)
            if !range.isEmpty { return NSRange(range, in: text) }
        }
        return nil
    }

    /// Where the word at `offset` of `old` is in the edited text: always the start of a word there, as an edit can
    /// join the old word to its neighbours. A word the edit changed or removed gives the word where the edit begins.
    /// The end of the text stays the end, also when text is appended.
    static func offset(_ offset: Int, in old: String, movedTo new: String) -> Int {
        guard offset < old.utf16.count else { return new.utf16.count }
        if let range = wordRange(near: offset, in: old) {
            // The whole word is carried, not its start: text inserted right before it belongs to neither side.
            let token = WordToken(word: "", nsRange: range, startTime: 0, endTime: 0)
            let moved = WordToken.remapped(try? JSONEncoder().encode([token]), from: old, to: new)
            if let word = try? JSONDecoder().decode([WordToken].self, from: moved).first {
                return wordOffset(near: word.nsRange.location, in: new)
            }
        }
        // The edit is measured in UTF-16 and can begin inside a character, where speech cannot start.
        let edit = TextEdit(from: TextIdentity(version: TextProjection.version, hash: ""), old: old, new: new)
        return wordOffset(near: edit.prefix, in: new)
    }

    /// UTF-16 units spoken per second, measured on the buffered words when there are any.
    private func unitsPerSecond(in words: [WordToken]) -> Double {
        guard let first = words.first, let last = words.last, last.endTime > first.startTime else {
            return 15 * Double(settings.speed)
        }
        return Double(NSMaxRange(last.nsRange) - first.nsRange.location) / (last.endTime - first.startTime)
    }

    func estimatedOffset(after seconds: Double) -> Int {
        let words = buffer.timedWords
        let unitsPerSecond = unitsPerSecond(in: words)
        if let first = words.first, let last = words.last, last.endTime > first.startTime {
            let target = Double(buffer.position) / SpeechOutput.sampleRate + seconds
            if target > last.endTime {
                return NSMaxRange(last.nsRange) + Int((target - last.endTime) * unitsPerSecond)
            }
            if target < first.startTime {
                return first.nsRange.location + Int((target - first.startTime) * unitsPerSecond)
            }
        }
        return offset + Int(seconds * unitsPerSecond)
    }

    func seek(to frame: Int) -> Bool {
        guard buffer.available.contains(frame), player.seek(to: frame) else { return false }
        let time = Double(frame) / SpeechOutput.sampleRate
        let words = buffer.timedWords
        if let word = words.last(where: { $0.startTime <= time }) ?? words.first {
            offset = word.nsRange.location
        }
        updateWord()
        return true
    }

    func pause() {
        key = UUID()
        ticker?.cancel()
        ticker = nil
        producer?.cancel()
        producer = nil
        refill?.finish()
        refill = nil
        player.pause()
        updateWord()
    }

    func stop() {
        pause()
        player.stop()
    }
}
