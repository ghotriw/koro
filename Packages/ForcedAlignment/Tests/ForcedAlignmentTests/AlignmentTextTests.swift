import Foundation
import Testing

@testable import ForcedAlignment

private func shown(_ text: AlignmentText) -> [String] {
    text.wordRanges.map { (text.text as NSString).substring(with: $0) }
}

@Test func wordRangesAreUTF16CoordinatesOfTheText() throws {
    let text = try AlignmentText("Привіт, **світе** 😀 hobbit-hole!\n\nДруга.")
    #expect(shown(text) == ["Привіт", "світе", "hobbit", "hole", "Друга"])
    #expect(text.wordOfSpokenWord == [0, 1, 2, 3, 4])
}

@Test func onlyTheSpokenRangesAreReadAndTimed() throws {
    let whole = "Before.\n🎧 A picture.\nAfter." as NSString
    let text = try AlignmentText(
        whole as String, spokenRanges: [whole.range(of: "Before.\n"), whole.range(of: "After.")])
    #expect(text.text == whole as String)
    #expect(text.spokenText == "Before.\n\nAfter.")
    #expect(shown(text) == ["Before", "After"])
}

@Test(arguments: [
    [NSRange(location: 5, length: 3), NSRange(location: 0, length: 3)],
    [NSRange(location: 0, length: 4), NSRange(location: 3, length: 2)],
    [NSRange(location: 8, length: 4)], [NSRange(location: NSNotFound, length: 0)], [NSRange(location: 0, length: -1)],
    [NSRange(location: 1, length: Int.max)],
])
func spokenRangesOutOfOrderOrOutsideTheTextAreRefused(ranges: [NSRange]) {
    #expect(throws: AlignmentError.self) { try AlignmentText("One two th", spokenRanges: ranges) }
}
