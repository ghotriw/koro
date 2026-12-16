import Foundation

/// The bundled NPZ contains one NumPy v1 little-endian Float32 table per voice.
public enum VoiceTable {
    public static func decode(_ data: Data) throws -> [Float] {
        guard data.count >= 10, data.starts(with: [0x93, 78, 85, 77, 80, 89, 1, 0]) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let offset = 10 + Int(data[8]) + 256 * Int(data[9])
        guard data.count == offset + 510 * 256 * MemoryLayout<Float>.size,
              let header = String(data: data[10..<offset], encoding: .ascii),
              header.contains("'descr': '<f4'"), header.contains("'fortran_order': False"),
              header.contains("'shape': (510, 1, 256)") else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return data.withUnsafeBytes { bytes in
            (0..<(510 * 256)).map {
                bytes.loadUnaligned(fromByteOffset: offset + $0 * MemoryLayout<Float>.size, as: Float.self)
            }
        }
    }
}
