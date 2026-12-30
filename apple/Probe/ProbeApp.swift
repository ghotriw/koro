import KoroBindings
import SwiftUI
import Synchronization
import UIKit

/// Runs the core once and shows what it measures, on the console too. scripts/probe/run-apple.sh starts it.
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

    /// The player of the core speaks a chapter. Its sound is measured, not played.
    private static func speak(_ say: @escaping Say) throws {
        let speaking = try Speaking(files: .documentsDirectory)
        say("first sound with the loading of the model after \(try speaking.jump(to: 0))")
        say("a jump while it speaks: \(try speaking.jump(to: 0.5))")
        say(try speaking.waitForMake())
        say("a jump while it rests: \(try speaking.jump(to: 0.75))")
        _ = try speaking.waitForMake()
        say("the start of the chapter: \(try speaking.jump(to: 0))")
        say("a pause: back after \(try speaking.pause())")
        say(memory())
        say("the model is gone: \(speaking.player.unloadModel()), \(memory())")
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

/// What the app does for speech, but for the sound: it carries out the commands of the player and takes what is made.
private final class Speaking: Sendable {
    private struct State {
        var speak: UInt64 = 0
        var failure: (any Error)?
    }

    let player: KoroPlayer
    private let entry: Entry
    private let folder = URL.temporaryDirectory.appending(path: UUID().uuidString)
    private let makes = DispatchQueue(label: "makes")
    private let state = Mutex(State())
    private let clock = ContinuousClock()

    init(files: URL) throws {
        let text = try String(contentsOf: files.appending(path: "chapter.txt"), encoding: .utf8)
        let library = try KoroLibrary.open(folder: folder.path)
        let new = FolderProperties(name: "Probe", icon: "book", continuousPlayback: false)
        let id = try library.addEntry(
            folder: library.addFolder(new: new, cover: nil, parent: nil), title: "Chapter", markdown: text)
        entry = try library.entry(id: id)
        player = KoroPlayer(library: library, models: KoroModels(folder: files.path))
        handle(.voiceChosen(Speech(voice: "phonon:Zoey", speed: 1)))
        handle(.reader(reader: 1, event: .opened(book: nil, place: place(0), isChosen: false)))
    }

    deinit { try? FileManager.default.removeItem(at: folder) }

    private func place(_ share: Double) -> TextPlace {
        TextPlace(entry: entry.id, offset: UInt32(Double(entry.textLength) * share), text: entry.text)
    }

    private func handle(_ event: PlayerEvent) {
        for command in player.handle(event: event).commands {
            switch command.action {
            case .speak: state.withLock { $0.speak = command.number }
            case .make: makes.async { self.make(command.number) }
            default: break
            }
        }
    }

    private func make(_ number: UInt64) {
        do {
            try player.make(number: number)
            handle(.sound(number: number, report: .made))
        } catch {
            state.withLock { $0.failure = error }
            handle(.sound(number: number, report: .makeFailed))
        }
    }

    /// A word at this share of the text is tapped. Returns when its sound is there.
    func jump(to share: Double) throws -> Duration {
        let start = clock.now
        handle(.reader(reader: 1, event: .wordTapped(place(share))))
        while true {
            switch player.take(number: state.withLock(\.speak), from: nil, count: 2_400) {
            case .samples: return clock.now - start
            case .notYet: Thread.sleep(forTimeInterval: 0.002)
            // Without a model there is nothing to end, and nothing begins either.
            case .end: throw state.withLock(\.failure) ?? CoreError.Failed(reason: "nothing is spoken: is the model there?")
            }
        }
    }

    /// Returns when the engine has made enough, and says how much that is.
    func waitForMake() throws -> String {
        let start = clock.now
        let before = made()
        try rest()
        let (seconds, work) = (made() - before, (clock.now - start) / .seconds(1))
        return String(format: "%.1f s more of sound in %.1f s: %.2fx", seconds, work, seconds / work)
    }

    /// Seconds of sound from where the user is.
    private func made() -> Double {
        let number = state.withLock(\.speak)
        guard case .samples(_, let samples) = player.take(number: number, from: nil, count: 24_000 * 600) else { return 0 }
        return Double(samples.count) / 4 / 24_000
    }

    /// Returns when the engine has stopped.
    func pause() throws -> Duration {
        let start = clock.now
        handle(.button(from: .reader(1), button: .pause))
        try rest()
        return clock.now - start
    }

    /// The engine can also fail after its first sound.
    private func rest() throws {
        makes.sync {}
        if let failure = state.withLock(\.failure) { throw failure }
    }
}
