import AVFoundation
import KoroBindings

/// Speech that is being encoded into an MP4 file, in AAC. `AVAudioFile` notes how much silence the encoder puts first, so every
/// word is heard at its time. It bears a rest of minutes, also while the app is stopped in the background.
nonisolated final class SpeechFile: SpeechEncoder, @unchecked Sendable {
    // Only the thread that does the work uses it.
    private let file: AVAudioFile
    private let url: URL
    private var count = 0

    init(_ path: String) throws {
        url = URL(filePath: path)
        file = try AVAudioFile(
            forWriting: url,
            settings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: Self.rate, AVNumberOfChannelsKey: 1, AVEncoderBitRateKey: 48_000,
            ])
    }

    private static let rate = 24_000.0

    func append(samples: Data) throws {
        let count = samples.count / MemoryLayout<Float>.size
        guard count > 0 else { return }
        guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(count)),
            let channel = buffer.floatChannelData
        else { throw EncoderError.Failed(reason: "The sound does not fit into the memory.") }
        _ = samples.copyBytes(to: UnsafeMutableBufferPointer(start: channel[0], count: count))
        buffer.frameLength = AVAudioFrameCount(count)
        try told { try file.write(from: buffer) }
        self.count += count
    }

    func finish() throws {
        file.close()
        try told { try Self.check(url, has: count) }
    }

    /// Closing a file says nothing of a disk that is full, and what is there takes the place of audio that plays.
    static func check(_ url: URL, has count: Int) throws {
        guard try AVAudioFile(forReading: url).length == count else { throw CocoaError(.fileWriteUnknown) }
    }

    func cancel() { file.close() }

    /// The core knows no other error.
    private func told(_ work: () throws -> Void) throws {
        do { try work() } catch { throw EncoderError.Failed(reason: error.localizedDescription) }
    }
}

/// What the jobs of the core need of the system.
nonisolated final class SystemTools: WorkTools {
    private let folder: URL
    private let show: @Sendable (String, UInt8) -> Void

    /// `folder` is on the disk of the library. `show` is told how many percent of an entry are made, on any thread.
    init(folder: URL, show: @escaping @Sendable (String, UInt8) -> Void) { (self.folder, self.show) = (folder, show) }

    func freeSpace() -> UInt64? {
        // The URL is made anew: it would keep what it saw first.
        let values = try? URL(filePath: folder.path(percentEncoded: false)).resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        return values?.volumeAvailableCapacityForImportantUsage.map { UInt64(clamping: $0) }
    }

    func encoder(file: String) throws -> any SpeechEncoder {
        do { return try SpeechFile(file) } catch { throw EncoderError.Failed(reason: error.localizedDescription) }
    }

    /// Nothing in the app chooses a recording yet, so no job asks for this.
    func converter(from: String, to: String, conversion: Conversion) throws -> any RecordingConverter {
        throw EncoderError.Failed(reason: "Recordings cannot be converted yet.")
    }

    func progress(entry: String, percent: UInt8) { show(entry, percent) }
}
