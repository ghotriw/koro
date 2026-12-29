import AVFoundation
import KoroBindings

/// Sound that is being encoded into an MP4 file, in AAC-LC. `AVAudioFile` notes how much silence the encoder puts first, so all of it is
/// heard at its time. It bears a rest of minutes, also while the app is stopped in the background.
nonisolated final class AACFile {
    private let file: AVAudioFile
    private let url: URL
    /// Samples of each channel that are in the file.
    private(set) var count = 0

    init(_ path: String, rate: Double, channels: Int, bitRate: Int) throws {
        url = URL(filePath: path)
        file = try AVAudioFile(
            forWriting: url,
            settings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: rate, AVNumberOfChannelsKey: channels, AVEncoderBitRateKey: bitRate,
            ])
    }

    /// Adds so many samples of each channel, which `fill` puts into the buffer.
    func append(_ count: Int, fill: (AVAudioPCMBuffer) throws -> Void) throws {
        guard count > 0 else { return }
        guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(count))
        else { throw EncoderError.Failed(reason: "The sound does not fit into the memory.") }
        buffer.frameLength = AVAudioFrameCount(count)
        try fill(buffer)
        try file.write(from: buffer)
        self.count += count
    }

    func finish() throws {
        file.close()
        try Self.check(url, has: count)
    }

    /// Closing a file says nothing of a disk that is full, and what is there takes the place of audio that plays.
    static func check(_ url: URL, has count: Int) throws {
        guard try AVAudioFile(forReading: url).length == count else { throw CocoaError(.fileWriteUnknown) }
    }

    func cancel() { file.close() }
}

/// The core knows no other error.
nonisolated func told<T>(_ work: () throws -> T) throws -> T {
    do { return try work() } catch let error as EncoderError { throw error } catch {
        throw EncoderError.Failed(reason: error.localizedDescription)
    }
}

/// Speech that is being encoded.
nonisolated final class SpeechFile: SpeechEncoder, @unchecked Sendable {
    // Only the thread that does the work uses it.
    private let file: AACFile

    init(_ path: String) throws { file = try AACFile(path, rate: 24_000, channels: 1, bitRate: 48_000) }

    func append(samples: Data) throws {
        let count = samples.count / MemoryLayout<Float>.size
        try told {
            try file.append(count) { buffer in
                _ = samples.copyBytes(to: UnsafeMutableBufferPointer(start: buffer.floatChannelData![0], count: count))
            }
        }
    }

    func finish() throws { try told { try file.finish() } }

    func cancel() { file.cancel() }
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
        try told { try SpeechFile(file) }
    }

    func converter(from: String, to: String, conversion: Conversion) throws -> any RecordingConverter {
        try told { try RecordingFile(from, to, conversion) }
    }

    func progress(entry: String, percent: UInt8) { show(entry, percent) }
}
