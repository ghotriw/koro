import Foundation
import KoroLibrary
import Synchronization

/// One chapter, one absolute PCM timeline across synthesis calls. Only the producer
/// writes samples. The player pulls short slices, never waiting for a whole group.
nonisolated final class SpeechBuffer: Sendable {
    static let hz = Int(SpeechOutput.sampleRate)

    private struct Chunk {
        let start: Int
        let samples: [Float]
        var end: Int { start + samples.count }
    }

    private struct State {
        var chunks: [Chunk] = []
        var words: [WordToken] = []
        var generation = 0
        var filling = false
        var end = 0
        var committed = 0
        var position = 0
        var continuation: Int?
        var requestedWord: Int?
        var rate = 1.0

        var lead: SpeechStream.Lead {
            .init(seconds: Double(max(0, end - position)) / Double(hz), rate: rate)
        }

        mutating func trim() {
            // Keep provisional samples until a boundary confirms their source.
            let cutoff = min(committed, position - 30 * hz)
            if let last = chunks.lastIndex(where: { $0.end <= cutoff }) {
                chunks.removeFirst(last + 1)
            }
            let time = Double(chunks.first?.start ?? end) / Double(hz)
            words.removeAll { $0.endTime <= time }
        }

        mutating func complete(_ group: SpeechStream.Group, base: Int) {
            committed = base + group.frames.upperBound
            continuation = group.source.upperBound
            // Completed groups before the target cannot be played. Advance the
            // cursor so they neither fill the lead nor accumulate beyond rewind.
            if let target = requestedWord, target >= group.source.upperBound {
                position = committed
            }
            let shift = Double(base) / Double(hz)
            if let target = requestedWord, target < group.source.upperBound {
                if let word = group.words.first(where: { NSLocationInRange(target, $0.nsRange) }) {
                    position = min(committed, Int(((shift + word.startTime) * Double(hz)).rounded()))
                }
                requestedWord = nil
            }
            words.append(
                contentsOf: group.words.map {
                    WordToken(
                        word: $0.word, nsRange: $0.nsRange,
                        startTime: shift + $0.startTime, endTime: shift + $0.endTime)
                })
            trim()
        }
    }

    private let state: Mutex<State>

    init(waitForWord: Int? = nil) {
        state = Mutex(State(requestedWord: waitForWord))
    }

    var position: Int { state.withLock { $0.position } }
    var continuation: Int? { state.withLock { $0.continuation } }
    var lead: SpeechStream.Lead { state.withLock { $0.lead } }
    var available: Range<Int> {
        state.withLock { ($0.chunks.first?.start ?? $0.end)..<$0.end }
    }

    func setRate(_ rate: Double) {
        state.withLock { $0.rate = rate }
    }

    // A missing source map can turn the entire chapter into one group. Allow
    // up to two minutes of uncommitted PCM (~11.5 MB), then ask the owner to
    // cancel synthesis and report the failure instead of dropping speech.
    func beginFill(onOverflow: @escaping @Sendable () -> Void) -> SpeechStream? {
        state.withLock { s in
            guard !s.filling, s.lead.needsRefill else { return nil }
            s.filling = true
            let id = s.generation
            let base = s.committed
            return SpeechStream(
                audio: { [self] samples in
                    let overflow = state.withLock { s in
                        guard s.generation == id, !samples.isEmpty else { return false }
                        guard s.end - s.committed + samples.count <= 120 * Self.hz else {
                            s.generation += 1
                            return true
                        }
                        s.chunks.append(Chunk(start: s.end, samples: samples))
                        s.end += samples.count
                        return false
                    }
                    if overflow { onOverflow() }
                },
                completed: { [self] group in
                    state.withLock { s in
                        guard s.generation == id else { return }
                        s.complete(group, base: base)
                    }
                },
                lead: { [self] in
                    state.withLock { s in
                        s.generation == id ? s.lead : .init(seconds: 120, rate: 1)
                    }
                })
        }
    }

    /// Invalidate callbacks before cancelling the producer. If playback crossed the
    /// last boundary, preserve its cursor to skip already heard frames on regeneration.
    func endFill() {
        state.withLock { s in
            s.generation += 1
            s.filling = false
            s.chunks.removeAll { $0.start >= s.committed }
            s.end = s.committed
        }
    }

    func clear() {
        state.withLock { s in
            s = State(generation: s.generation + 1, rate: s.rate)
        }
    }

    func move(to frame: Int) -> Bool {
        state.withLock { s in
            guard s.requestedWord == nil, frame >= (s.chunks.first?.start ?? 0), frame <= s.end else { return false }
            s.position = frame
            s.trim()
            return true
        }
    }

    var timedWords: [WordToken] { state.withLock { $0.words } }

    func word(at frame: Int) -> WordToken? {
        let time = Double(frame) / Double(Self.hz)
        return state.withLock { s in
            s.words.last { $0.startTime <= time && time < $0.endTime }
        }
    }

    func samples(from frame: Int, limit: Int) -> ArraySlice<Float>? {
        state.withLock { s in
            // Word timing may have advanced the cursor since the player read it.
            // Rewinding requires an explicit move before scheduling earlier audio.
            guard s.requestedWord == nil, frame >= s.position, let chunk = s.chunks.first(where: { $0.end > frame }),
                frame >= chunk.start
            else { return nil }
            return chunk.samples.dropFirst(frame - chunk.start).prefix(limit)
        }
    }
}
