import KoroBindings
import AVFoundation
import SwiftUI
import Synchronization
import UIKit

/// Runs the core once and shows what it measures, on the console too. scripts/run-apple.sh starts it.
@main
struct ProbeApp: App {
    @State private var report = Report()

    var body: some Scene {
        WindowGroup {
            ScrollView { Text(report.lines.joined(separator: "\n")).monospaced().padding() }
                .task {
                    UIApplication.shared.isIdleTimerDisabled = true
                    await report.run()
                }
        }
    }
}

@MainActor @Observable
final class Report {
    private(set) var lines: [String] = []

    func run() async {
        for await line in Probe.lines() {
            print("PROBE \(line)")
            lines.append(line)
        }
    }
}

enum Probe {
    typealias Say = @Sendable (String) -> Void

    static func lines() -> AsyncStream<String> {
        AsyncStream { lines in
            // The core blocks: a thread of its own, not one of Swift's.
            Thread.detachNewThread {
                let say: Say = { lines.yield($0) }
                do {
                    try speak(say)
                    try align(say)
                    say("DONE")
                } catch {
                    say("FAILED \(error)")
                }
                lines.finish()
            }
        }
    }

    private static func speak(_ say: @escaping Say) throws {
        let files = URL.documentsDirectory
        let text = try String(contentsOf: files.appending(path: "chapter.txt"), encoding: .utf8)
        let clock = ContinuousClock()
        var start = clock.now
        let phonon = try Phonon(model: files.appending(path: "phonon").path)
        say("phonon loaded in \(clock.now - start)")

        try AVAudioSession.sharedInstance().setCategory(.playback)
        try AVAudioSession.sharedInstance().setActive(true)
        let player = try Player()
        start = clock.now
        let listener = Listener(player: player, say: say)
        try phonon.speak(text: text, voice: "Zoey", durationDelta: 0, listener: listener)
        say("stopped, back after \(clock.now - listener.stopped)")
        let work = (clock.now - start) / .seconds(1)
        let (bytes, blocks, words) = listener.counts
        let made = Double(bytes) / 4 / 24000
        say(String(format: "%.1f s of sound, %.2fx, %d blocks, %d words", made, made / work, blocks, words))
        player.stop()
        say(memory())
    }

    private static func align(_ say: Say) throws {
        let files = URL.documentsDirectory
        let clock = ContinuousClock()
        var start = clock.now
        let aligner = try Aligner(model: files.appending(path: "conformer.mlmodelc").path)
        say("aligner loaded in \(clock.now - start)")
        let text = try String(contentsOf: files.appending(path: "short.txt"), encoding: .utf8)
        let recording = files.appending(path: "short.mp3").path
        start = clock.now
        let words = try aligner.align(recording: recording, text: text, listener: Heard(goesOn: true))
        say("aligned \(words.count) words, \(words.count(where: \.spoken)) spoken, in \(clock.now - start)")
        for found in words.prefix(3) {
            let range = NSRange(Int(found.word.startOffset)..<Int(found.word.endOffset))
            say("  \(found.word.start) \(found.word.end) \((text as NSString).substring(with: range))")
        }
        let chapter = try String(contentsOf: files.appending(path: "chapter.txt"), encoding: .utf8)
        start = clock.now
        let all = try aligner.align(
            recording: files.appending(path: "chapter.mp3").path, text: chapter, listener: Heard(goesOn: true))
        say("chapter: \(all.count) words, \(all.count(where: \.spoken)) spoken, in \(clock.now - start)")
        do {
            _ = try aligner.align(recording: recording, text: text, listener: Heard(goesOn: false))
            say("NOT cancelled")
        } catch CoreError.Cancelled {
            say("alignment cancelled")
        }
        say(memory())
    }

    private static func memory() -> String {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        _ = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return "memory \(info.phys_footprint >> 20) MB, peak \(info.ledger_phys_footprint_peak >> 20) MB"
    }
}

private final class Heard: AlignmentListener {
    private let goesOn: Bool
    init(goesOn: Bool) { self.goesOn = goesOn }
    func heard(seconds: Double) -> Bool { goesOn }
}

private final class Listener: SpeechListener {
    private struct State {
        var bytes = 0
        var blocks = 0
        var words = 0
        var stopped = ContinuousClock.now
    }

    private let state = Mutex(State())
    private let player: Player
    private let say: Probe.Say
    private let start = ContinuousClock.now

    init(player: Player, say: @escaping Probe.Say) {
        (self.player, self.say) = (player, say)
    }

    var stopped: ContinuousClock.Instant { state.withLock { $0.stopped } }
    var counts: (Int, Int, Int) { state.withLock { ($0.bytes, $0.blocks, $0.words) } }

    func sound(samples: Data) -> Bool {
        let isFirst = state.withLock { state in
            state.blocks += 1
            state.bytes += samples.count
            return state.blocks == 1
        }
        if isFirst { say("first sound after \(ContinuousClock.now - start)") }
        player.add(samples)
        // Stops from inside the call, which must come back at once.
        guard ContinuousClock.now - start > .seconds(25) else { return true }
        state.withLock { $0.stopped = .now }
        return false
    }

    func group(end: UInt32, words: [TimedWord]) -> Bool {
        state.withLock { $0.words += words.count }
        return true
    }
}

private final class Player: Sendable {
    private let engine = AVAudioEngine()
    private let node = AVAudioPlayerNode()
    private let format = AVAudioFormat(standardFormatWithSampleRate: 24000, channels: 1)!

    init() throws {
        engine.attach(node)
        try engine.connectNode(node, to: engine.mainMixerNode, format: format)
        // Measured, not listened to.
        engine.mainMixerNode.outputVolume = 0
        try engine.start()
        try node.playAudio()
    }

    func add(_ samples: Data) {
        let count = samples.count / 4
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count))!
        buffer.frameLength = AVAudioFrameCount(count)
        _ = samples.copyBytes(to: UnsafeMutableBufferPointer(start: buffer.floatChannelData![0], count: count))
        node.scheduleBuffer(buffer, completionHandler: nil)
    }

    func stop() { engine.stop() }
}
