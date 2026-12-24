import AVFoundation
import Foundation
import Synchronization
import Testing

@testable import Koro
@testable import KoroLibrary

struct SpeechBufferTests {
    private func fill(_ buffer: SpeechBuffer) throws -> SpeechStream {
        try #require(buffer.beginFill { Issue.record("Unexpected overflow") })
    }

    @Test func pauseDropsOnlyProvisionalAudioAndRejectsLateCallbacks() throws {
        let buffer = SpeechBuffer()
        let first = try fill(buffer)
        first.audio([1, 2])
        first.completed(.init(source: 4..<9, frames: 0..<2, words: []))
        first.audio([3, 4])
        #expect(buffer.move(to: 3))
        buffer.endFill()
        #expect(buffer.available == 0..<2)
        #expect(buffer.continuation == 9)
        let second = try fill(buffer)
        first.audio([99])
        first.completed(.init(source: 9..<30, frames: 2..<5, words: []))
        #expect(first.lead().full)
        second.audio([3, 4])
        #expect(buffer.samples(from: buffer.position, limit: 10) == [4])
        #expect(buffer.continuation == 9)
        buffer.clear()
        second.audio([5])
        #expect(buffer.available.isEmpty)
        #expect(buffer.continuation == nil)
    }

    @Test func wordResolutionBetweenCursorReadAndSchedulingRejectsStaleAudio() throws {
        let buffer = SpeechBuffer(waitForWord: 4)
        let stream = try fill(buffer)
        stream.audio([1, 2, 3, 4])
        let stale = buffer.position
        let word = WordToken(
            word: "tea", nsRange: NSRange(location: 4, length: 3),
            startTime: 2 / SpeechOutput.sampleRate, endTime: 4 / SpeechOutput.sampleRate)
        stream.completed(.init(source: 0..<7, frames: 0..<4, words: [word]))

        #expect(buffer.samples(from: stale, limit: 4) == nil)
        #expect(buffer.samples(from: buffer.position, limit: 4) == [3, 4])
        #expect(buffer.move(to: stale))
        #expect(buffer.samples(from: stale, limit: 4) == [1, 2, 3, 4])
    }

    @Test func wordStartAndRefillUseOneFrameTimeline() throws {
        let buffer = SpeechBuffer(waitForWord: 6)
        let first = try fill(buffer)
        first.audio(Array(repeating: 1, count: SpeechBuffer.hz))
        #expect(buffer.samples(from: 0, limit: 1) == nil)
        let word = WordToken(word: "café", nsRange: NSRange(location: 5, length: 4), startTime: 0.5, endTime: 1)
        first.completed(.init(source: 0..<10, frames: 0..<SpeechBuffer.hz, words: [word]))
        #expect(buffer.position == 12000)
        buffer.endFill()
        let second = try fill(buffer)
        second.audio(Array(repeating: 2, count: SpeechBuffer.hz))
        let next = WordToken(word: "tea", nsRange: NSRange(location: 10, length: 3), startTime: 0, endTime: 0.5)
        second.completed(.init(source: 10..<13, frames: 0..<SpeechBuffer.hz, words: [next]))
        #expect(buffer.word(at: 24000)?.word == "tea")
        #expect(buffer.word(at: 36000) == nil)
        #expect(buffer.lead.seconds == 1.5)
    }

    @Test func distantWordDoesNotStopSynthesisBeforePlaybackCanStart() throws {
        let buffer = SpeechBuffer(waitForWord: 2)
        let stream = try fill(buffer)
        let output = SpeechOutput(stream: stream, offset: 0)
        let second = [Float](repeating: 0, count: SpeechBuffer.hz)
        for offset in 1...2 {
            for _ in 0..<60 { try output.append(second) }
            #expect(output.complete(to: offset, words: []))
        }
        #expect(stream.lead().seconds == 0)
        #expect(buffer.available.count == 30 * SpeechBuffer.hz)
        #expect(buffer.samples(from: buffer.position, limit: 1) == nil)
        buffer.endFill()
        let next = try fill(buffer)
        next.audio([1, 2])
        let word = WordToken(
            word: "a", nsRange: NSRange(location: 2, length: 1),
            startTime: 1 / SpeechOutput.sampleRate, endTime: 2 / SpeechOutput.sampleRate)
        next.completed(.init(source: 2..<3, frames: 0..<2, words: [word]))
        #expect(buffer.samples(from: buffer.position, limit: 1) == [2])
    }

    @Test func rewindKeepsWordsAtTheStartOfAPartiallyRetainedChunk() throws {
        let buffer = SpeechBuffer()
        let stream = try fill(buffer)
        let hz = SpeechBuffer.hz
        let chunk = [Float](repeating: 0, count: 2 * hz)
        for _ in 0..<17 { stream.audio(chunk) }
        let word = WordToken(
            word: "tea", nsRange: NSRange(location: 0, length: 3),
            startTime: 2, endTime: 2.5)
        stream.completed(.init(source: 0..<3, frames: 0..<(34 * hz), words: [word]))
        #expect(buffer.move(to: 33 * hz))
        #expect(buffer.move(to: 2 * hz))
        #expect(buffer.word(at: buffer.position)?.word == "tea")
        #expect(buffer.move(to: 34 * hz))
        #expect(buffer.word(at: 2 * hz) == nil)
    }

    @Test func rewindWindowAndRefillFollowPlayback() throws {
        let buffer = SpeechBuffer()
        let stream = try fill(buffer)
        let second = [Float](repeating: 0, count: SpeechBuffer.hz)
        for i in 0..<120 {
            stream.audio(second)
            stream.completed(
                .init(source: i..<(i + 1), frames: (i * second.count)..<((i + 1) * second.count), words: []))
        }
        #expect(stream.lead().full)
        buffer.endFill()
        #expect(buffer.beginFill {} == nil)
        #expect(buffer.move(to: 50 * second.count))
        #expect(buffer.available.lowerBound == 20 * second.count)
        #expect(!buffer.move(to: 19 * second.count))
        #expect(!buffer.lead.needsRefill)
        buffer.setRate(2)
        #expect(buffer.lead.needsRefill)
        _ = try fill(buffer)
    }

    @Test func missingBoundariesSignalOverflowOnceAndNeverCommitTruncatedAudio() throws {
        let buffer = SpeechBuffer()
        let failures = Mutex(0)
        let stream = try #require(buffer.beginFill { failures.withLock { $0 += 1 } })
        let second = [Float](repeating: 0, count: SpeechBuffer.hz)
        for _ in 0..<150 { stream.audio(second) }
        stream.completed(.init(source: 0..<50, frames: 0..<(150 * second.count), words: []))
        #expect(failures.withLock { $0 } == 1)
        #expect(buffer.available.count == 120 * second.count)
        #expect(buffer.continuation == nil)
    }
}

extension SpeechBufferTests {
    /// The engine stops by itself when the output's format changes.
    @MainActor @Test func playbackContinuesFromItsPlaceAfterTheEngineStops() throws {
        let engine = AVAudioEngine()
        let buffer = SpeechBuffer()
        let player = try SpeechPlayer(buffer: buffer, engine: engine)
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 24000, channels: 1))
        try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 1024)
        let pcm = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 1024))
        let stream = try fill(buffer)
        stream.audio([Float](repeating: 0.1, count: 72000))
        stream.completed(.init(source: 0..<5, frames: 0..<72000, words: []))
        func render() throws {
            for _ in 0..<8 {
                _ = try engine.renderOffline(1024, to: pcm)
                try player.tick()
            }
        }
        try player.tick()
        try render()
        let place = buffer.position
        #expect(place > 0)

        engine.stop()
        try player.tick()
        #expect(engine.isRunning && player.playing)
        #expect(buffer.position >= place)
        try render()
        #expect(buffer.position > place)
    }

    @MainActor @Test func offlinePlaybackRendersAndSeeksBufferedSpeech() throws {
        let engine = AVAudioEngine()
        let buffer = SpeechBuffer()
        let player = try SpeechPlayer(buffer: buffer, engine: engine)
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 24000, channels: 1))
        try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 1024)
        let pcm = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 1024))
        let stream = try fill(buffer)
        try player.tick()
        #expect(!player.playing)
        stream.audio((0..<24000).map { sin(Float($0) * 0.1) * 0.1 })
        stream.completed(.init(source: 0..<5, frames: 0..<24000, words: []))
        player.setRate(1.5)
        try player.tick()
        var audible = false
        for _ in 0..<8 {
            let status = try engine.renderOffline(1024, to: pcm)
            if status == .success {
                let samples = UnsafeBufferPointer(start: pcm.floatChannelData![0], count: Int(pcm.frameLength))
                if samples.contains(where: { abs($0) > 0.001 }) { audible = true }
            }
            try player.tick()
        }
        #expect(audible)
        #expect(buffer.position > 0)
        #expect(!player.seek(to: 25000))
        #expect(player.seek(to: 1200))
        #expect(buffer.position == 1200)
        try player.tick()
        player.pause()
        #expect(buffer.available.count == 24000)
        player.stop()
        #expect(buffer.available.isEmpty)
    }
}
