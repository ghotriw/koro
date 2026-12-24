import AVFoundation

/// Driven by the session's playback tick. Keep only a short queue in AVAudioEngine
/// so cancellation and seeking never require scheduling the entire chapter again.
final class SpeechPlayer {
    let buffer: SpeechBuffer
    private let engine: AVAudioEngine
    private let node = AVAudioPlayerNode()
    /// Changes the rate in the time domain, as `AVPlayer` does for saved audio. `AVAudioUnitTimePitch` works on the
    /// spectrum and makes a voice sound hollow.
    private let timeStretch = AVAudioUnitTimeEffect(
        audioComponentDescription: AudioComponentDescription(
            componentType: kAudioUnitType_FormatConverter, componentSubType: kAudioUnitSubType_AUiPodTimeOther,
            componentManufacturer: kAudioUnitManufacturer_Apple, componentFlags: 0, componentFlagsMask: 0))
    private let format = AVAudioFormat(standardFormatWithSampleRate: SpeechOutput.sampleRate, channels: 1)!
    private var origin = 0
    private var scheduled = 0
    private(set) var playing = false

    init(buffer: SpeechBuffer, engine: AVAudioEngine = AVAudioEngine()) throws {
        self.engine = engine
        self.buffer = buffer
        engine.attach(node)
        engine.attach(timeStretch)
        try engine.connectNode(node, to: timeStretch, format: format)
        try engine.connectNode(timeStretch, to: engine.mainMixerNode, format: format)
    }

    func setRate(_ rate: Float) {
        // The unit's only parameter, at address 0, is the rate.
        let status = timeStretch.withAudioUnit { AudioUnitSetParameter($0, 0, kAudioUnitScope_Global, 0, rate, 0) }
        assert(status == noErr, "The playback rate was not set: \(status)")
        buffer.setRate(Double(rate))
    }

    private func updatePosition() {
        guard playing, let time = node.lastRenderTime, let local = node.playerTime(forNodeTime: time) else { return }
        let frame = min(scheduled, origin + Int(local.sampleTime))
        if frame > buffer.position { _ = buffer.move(to: frame) }
    }

    /// Call while playback is requested, including during preparation and underruns.
    func tick() throws {
        updatePosition()
        let position = buffer.position
        // The engine stops by itself when the output changes, such as on connecting Bluetooth: what was scheduled is
        // lost and is scheduled again from here.
        if playing && (position == scheduled || !engine.isRunning) {
            node.stop()
            playing = false
        }
        if !playing {
            origin = position
            scheduled = position
        }
        let target = position + SpeechBuffer.hz * 2
        while scheduled < target, let samples = buffer.samples(from: scheduled, limit: target - scheduled) {
            guard let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count))
            else { throw CocoaError(.fileReadUnknown) }
            pcm.frameLength = pcm.frameCapacity
            samples.withUnsafeBufferPointer {
                pcm.floatChannelData![0].update(from: $0.baseAddress!, count: $0.count)
            }
            if !engine.isRunning { try engine.start() }
            node.scheduleBuffer(pcm)
            scheduled += samples.count
        }
        guard scheduled > position, !playing else { return }
        try node.playAudio()
        playing = true
    }

    func seek(to frame: Int) -> Bool {
        guard buffer.move(to: frame) else { return false }
        node.stop()
        playing = false
        return true
    }

    func pause() {
        updatePosition()
        node.stop()
        engine.pause()
        playing = false
        buffer.endFill()
    }

    func stop() {
        node.stop()
        engine.stop()
        playing = false
        buffer.clear()
    }
}
