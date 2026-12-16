import Foundation

/// A voice is a raw little-endian Float32 table of 510 style vectors with 256 values each.
public enum VoiceTable {
    public static let byteCount = 510 * 256 * MemoryLayout<Float>.size

    public static func decode(_ data: Data) throws -> [Float] {
        guard data.count == byteCount else { throw CocoaError(.fileReadCorruptFile) }
        return data.withUnsafeBytes { bytes in
            (0..<(510 * 256)).map {
                bytes.loadUnaligned(fromByteOffset: $0 * MemoryLayout<Float>.size, as: Float.self)
            }
        }
    }
}
