import AVFoundation
import KoroBindings

/// Speech that sounds while it is made. The core has its sound, and this hands two seconds of it at a time to the system. After
/// `end` it says nothing any more.
final class LoadedSpeech: LoadedSound {
    var plays: Bool { didSet { if plays != oldValue { playsChanged() } } }
    var rate: Float { didSet { output.rate = rate } }

    private let number: UInt64
    private let output: SpeechEngine
    private let take: (_ from: UInt64?, _ count: UInt32) -> SpeechSound
    private let report: (UInt64, SoundReport) -> Void
    private let settle: (@escaping @MainActor () -> Void) -> Void
    /// The sample that is heard, counted from the first one of the `Speak`. None before the first sound: the core knows where
    /// that is.
    private var position: UInt64?
    /// While it sounds: the sample it began at, and the one after the last that the system has.
    private var origin: UInt64 = 0
    private var scheduled: UInt64 = 0
    private var isSounding = false
    /// All there was is played, and that is told.
    private var isDry = false
    /// The core does not know that yet. Then it gives nothing before there is enough, and until then every moment of it would sound
    /// alone.
    private var isTelling = false
    private var hasEnded = false
    /// The last seek that came before the first sound.
    private var seeking: (number: UInt64, sample: UInt64)?
    /// Since when the system does not let it sound.
    private var refusedSince: ContinuousClock.Instant?
    private var ticker: Timer?

    private static let ahead = UInt64(2 * SpeechEngine.samplesPerSecond)

    init(
        _ number: UInt64, _ output: SpeechEngine, rate: Float, plays: Bool,
        take: @escaping (_ from: UInt64?, _ count: UInt32) -> SpeechSound, report: @escaping (UInt64, SoundReport) -> Void,
        settle: @escaping (@escaping @MainActor () -> Void) -> Void
    ) {
        (self.number, self.output, self.rate, self.plays) = (number, output, rate, plays)
        (self.take, self.report, self.settle) = (take, report, settle)
        output.rate = rate
        playsChanged()
    }

    func end() {
        guard !hasEnded else { return }
        hasEnded = true
        silence()
        output.rest()
    }

    /// Of samples there is no "between": it is there at once.
    func seek(to seconds: Double, plays: Bool, number: UInt64) {
        guard !hasEnded else { return }
        silence()
        let sample = UInt64((max(seconds, 0) * SpeechEngine.samplesPerSecond).rounded())
        if position == nil {
            seeking = (number, sample)
        } else {
            position = sample
            report(number, .sought)
        }
        self.plays = plays
        playsChanged()
    }

    /// Whenever the engine was stopped, the next tick starts it.
    func goOn() {}

    private func playsChanged() {
        guard !hasEnded else { return }
        if plays {
            guard ticker == nil else { return }
            let ticker = Timer(timeInterval: 0.05, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.tick() } }
            // Also while the user scrolls.
            RunLoop.main.add(ticker, forMode: .common)
            self.ticker = ticker
            tick()
        } else {
            hear()
            silence()
            output.rest()
        }
    }

    /// The system drops what it has. The position stays.
    private func silence() {
        ticker?.invalidate()
        (ticker, isSounding, isDry, isTelling, refusedSince) = (nil, false, false, false, nil)
        output.stop()
    }

    /// Asks the system what is heard.
    private func hear() {
        guard isSounding, let position, let played = output.played else { return }
        self.position = max(position, min(scheduled, origin + played))
    }

    private func tick() {
        guard plays, !hasEnded, !isTelling else { return }
        hear()
        // The engine stops by itself when the output changes, such as to headphones, and loses what it had.
        if isSounding, position == scheduled || !output.isRunning {
            output.stop()
            isSounding = false
        }
        do {
            let isOver = try fill()
            refusedSince = nil
            tell(isOver)
        } catch {
            refused(error)
        }
    }

    /// Hands over what is made. Says whether the system has all there is.
    private func fill() throws -> Bool {
        var from = isSounding ? scheduled : position
        while true {
            let left = position.map { $0 + Self.ahead - (from ?? $0) } ?? Self.ahead
            guard left > 0 else { return false }
            let start: UInt64
            let samples: Data
            switch take(from, UInt32(left)) {
            case .samples(let first, let taken): (start, samples) = (first, taken)
            case .notYet: return false
            case .end:
                // Some texts make no sound, such as one of asterisks alone. The core takes an end only of what is loaded.
                if position == nil { isLoaded(at: seeking?.sample ?? 0) }
                return true
            }
            if position == nil { isLoaded(at: start) }
            if !isSounding {
                try output.start()
                (origin, scheduled) = (start, start)
            }
            output.add(samples)
            scheduled = start + UInt64(samples.count / SpeechEngine.bytesPerSample)
            from = scheduled
            if !isSounding {
                try output.play()
                isSounding = true
            }
        }
    }

    private func isLoaded(at start: UInt64) {
        position = start
        report(number, .loaded(nil))
        if let seeking { report(seeking.number, .sought) }
        seeking = nil
    }

    private func tell(_ isOver: Bool) {
        if isSounding, let position {
            isDry = false
            report(number, .time(Double(position) / SpeechEngine.samplesPerSecond))
        } else if isOver {
            // It stands there. A seek goes on, and else nobody stops the engine: that would keep the app awake.
            ticker?.invalidate()
            ticker = nil
            output.rest()
            report(number, .ended)
        } else if position != nil, !isDry {
            (isDry, isTelling) = (true, true)
            report(number, .ranDry)
            settle { [weak self] in self?.isTelling = false }
        }
    }

    /// For a moment that is no failure: a call can have taken the sound, and that is told in its own way.
    private func refused(_ error: any Error) {
        output.stop()
        isSounding = false
        let now = ContinuousClock.now
        guard let since = refusedSince else {
            refusedSince = now
            return
        }
        guard now - since > .seconds(2) else { return }
        logger.error("speech cannot sound: \(error, privacy: .public)")
        end()
        report(number, .failed)
    }
}

/// The part of the system that sounds samples. There is one, since only one speech sounds at a time.
final class SpeechEngine {
    static let samplesPerSecond = 24_000.0
    static let bytesPerSample = 4

    private let engine = AVAudioEngine()
    private let node = AVAudioPlayerNode()
    /// Changes the rate in the time domain, as `AVPlayer` does for a file. `AVAudioUnitTimePitch` works on the spectrum and makes a
    /// voice sound hollow.
    private let stretch = AVAudioUnitTimeEffect(
        audioComponentDescription: AudioComponentDescription(
            componentType: kAudioUnitType_FormatConverter, componentSubType: kAudioUnitSubType_AUiPodTimeOther,
            componentManufacturer: kAudioUnitManufacturer_Apple, componentFlags: 0, componentFlagsMask: 0))
    private let format = AVAudioFormat(standardFormatWithSampleRate: samplesPerSecond, channels: 1)!

    init(isMuted: Bool) throws {
        engine.attach(node)
        engine.attach(stretch)
        try engine.connectNode(node, to: stretch, format: format)
        try engine.connectNode(stretch, to: engine.mainMixerNode, format: format)
        if isMuted { engine.mainMixerNode.outputVolume = 0 }
    }

    var rate: Float = 1 {
        didSet {
            // The only parameter of the unit, at address 0.
            let status = stretch.withAudioUnit { AudioUnitSetParameter($0, 0, kAudioUnitScope_Global, 0, rate, 0) }
            if status != noErr { logger.error("the rate was not set: \(status)") }
        }
    }

    var isRunning: Bool { engine.isRunning }

    /// Samples that sounded since `play`.
    var played: UInt64? {
        guard let time = node.lastRenderTime, let here = node.playerTime(forNodeTime: time) else { return nil }
        return UInt64(max(here.sampleTime, 0))
    }

    func start() throws { if !engine.isRunning { try engine.start() } }

    /// 32-bit floats, right after those before them.
    func add(_ samples: Data) {
        let count = samples.count / Self.bytesPerSample
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count)) else { return }
        buffer.frameLength = buffer.frameCapacity
        _ = samples.copyBytes(to: UnsafeMutableBufferPointer(start: buffer.floatChannelData![0], count: count))
        node.scheduleBuffer(buffer, completionHandler: nil)
    }

    func play() throws { try node.playAudio() }

    /// Drops what was added. The engine runs on, for the next sound.
    func stop() { node.stop() }

    func rest() { engine.pause() }
}

/// Lets the core make speech, on a thread for that alone.
final class SpeechMaker {
    private let core: any KoroPlayerProtocol
    /// A call takes seconds, and one of Swift's threads must not wait so long.
    private let calls = DispatchQueue(label: "ghotriw.Koro.speech", qos: .userInitiated)
    /// The model is freed so long after it was used.
    private let idle: Duration
    private var freeing: Task<Void, Never>?
    /// How often it was asked for speech.
    private var asked = 0

    init(_ core: any KoroPlayerProtocol, idle: Duration = .seconds(60)) { (self.core, self.idle) = (core, idle) }

    func make(_ number: UInt64, report: @escaping @MainActor (UInt64, SoundReport) -> Void) {
        freeing?.cancel()
        asked += 1
        calls.async { [core, asked] in
            let result = Result { try core.make(number: number) }
            DispatchQueue.main.async {
                if case .failure(let error) = result {
                    logger.error("speech was not made: \(error, privacy: .public)")
                    report(number, .makeFailed)
                } else {
                    report(number, .made)
                }
                // Else it is used again already.
                if asked == self.asked { self.freeLater() }
            }
        }
    }

    /// The core keeps it while speech is wanted, and is asked again.
    private func freeLater() {
        freeing?.cancel()
        freeing = Task { [core, calls, idle] in
            while true {
                try? await Task.sleep(for: idle)
                guard !Task.isCancelled else { return }
                let isFree = await withCheckedContinuation { done in
                    calls.async { done.resume(returning: core.unloadModel()) }
                }
                if isFree { return }
            }
        }
    }
}
