import Foundation
import KoroKokoro
import Testing

@Test func rawVoiceOfExactSizeDecodesInOrder() throws {
    var floats = [Float](repeating: 0, count: 510 * 256)
    floats[0] = 1.5
    floats[130_559] = -2
    let decoded = try VoiceTable.decode(floats.withUnsafeBytes { Data($0) })
    #expect(decoded.count == 130_560)
    #expect(decoded.first == 1.5)
    #expect(decoded.last == -2)
}

@Test(arguments: [0, 522_239, 522_241])
func voiceOfOtherSizeIsRejected(size: Int) {
    #expect(throws: CocoaError.self) { try VoiceTable.decode(Data(count: size)) }
}
