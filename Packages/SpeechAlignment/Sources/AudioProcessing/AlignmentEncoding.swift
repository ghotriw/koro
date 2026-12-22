public struct AlignmentEncoding: Equatable, Sendable {
    public enum Codec: String, CaseIterable, Sendable {
        case aac = "AAC"
        case opus = "Opus"

        public var bitrates: [Int] {
            switch self {
            case .aac: [32, 48, 64, 80, 96, 128, 160, 192]
            case .opus: [32, 40, 48, 64, 80, 96, 128]
            }
        }

        public var defaultBitrate: Int { self == .aac ? 64 : 32 }
        public var fileExtension: String { self == .aac ? "m4a" : "caf" }
    }

    public let codec: Codec
    public let kbps: Int
    public let stereo: Bool

    public init(codec: Codec, kbps: Int, stereo: Bool) {
        self.codec = codec
        self.kbps = codec.bitrates.contains(kbps) ? kbps : codec.defaultBitrate
        self.stereo = stereo
    }
}
