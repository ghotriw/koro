import Foundation
import Testing

@testable import SpeechAlignmentCore

private func sub(_ text: String, _ range: NSRange) -> String {
    (text as NSString).substring(with: range)
}

@Test func synthesizedWordsMapToUTF16RangesInOriginalText() {
    let text = "Привіт, світе! 👋 Hello"
    let out = SynthesizedWordTiming.align(
        text: text,
        words: [
            .init(text: "Привіт", start: 0, end: 0.4), .init(text: "світе", start: 0.5, end: 0.9),
            .init(text: "Hello", start: 1.0, end: 1.3),
        ], duration: 1.4)
    #expect(out.map { sub(text, $0.range) } == ["Привіт", "світе", "Hello"])
    #expect(out.map(\.start) == [0, 0.5, 1.0])
    #expect(out.map(\.end) == [0.4, 0.9, 1.3])
}

@Test func curlyApostrophesMatchAndUnfoundWordsAreSkipped() {
    let text = "Don’t stop now"
    let out = SynthesizedWordTiming.align(
        text: text,
        words: [
            .init(text: "Don't", start: 0, end: 0.3), .init(text: "xyzzy", start: 0.3, end: 0.4),
            .init(text: "stop", start: 0.4, end: 0.7), .init(text: "now", start: 0.8, end: 1.0),
        ], duration: 1.0)
    #expect(out.map { sub(text, $0.range) } == ["Don’t", "stop", "now"])
}

@Test func repeatedWordsTakeTheNextOccurrence() {
    let text = "the the end"
    let out = SynthesizedWordTiming.align(
        text: text,
        words: [
            .init(text: "the", start: 0, end: 0.2), .init(text: "the", start: 0.3, end: 0.5),
            .init(text: "end", start: 0.6, end: 0.9),
        ], duration: 1.0)
    #expect(out.map(\.range.location) == [0, 4, 8])
}

@Test func untimedWordsShareTheGapInProportionToLength() {
    let text = "One two three four"
    let out = SynthesizedWordTiming.align(
        text: text,
        words: [
            .init(text: "One", start: 0, end: 1), .init(text: "four", start: 3, end: 4),
        ], duration: 4)
    #expect(out.map { sub(text, $0.range) } == ["One", "two", "three", "four"])
    #expect(out[1].start == 1 && out[1].end == 1.75)
    #expect(out[2].start == 1.75 && out[2].end == 3)
}

@Test func leadingAndTrailingUntimedWordsUseZeroAndDuration() {
    let text = "Alpha beta gamma"
    let out = SynthesizedWordTiming.align(text: text, words: [.init(text: "beta", start: 1, end: 2)], duration: 3)
    #expect(out.map(\.start) == [0, 1, 2])
    #expect(out.map(\.end) == [1, 2, 3])
}

@Test func outOfOrderTimestampsBecomeNonDecreasing() {
    let text = "a b c"
    let out = SynthesizedWordTiming.align(
        text: text,
        words: [
            .init(text: "a", start: 0.5, end: 0.4), .init(text: "b", start: 0.3, end: 0.6),
            .init(text: "c", start: 0.7, end: 0.9),
        ], duration: 1)
    #expect(out.count == 3)
    for w in out { #expect(w.end >= w.start) }
    for (x, y) in zip(out, out.dropFirst()) { #expect(y.start >= x.end) }
}

@Test func noTimestampsSpreadsTheTextOverTheDuration() {
    let out = SynthesizedWordTiming.align(text: "ab cd", words: [], duration: 2)
    #expect(out.map(\.start) == [0, 1])
    #expect(out.map(\.end) == [1, 2])
}

@Test func punctuationAroundSynthesizedWordsStaysOutOfTheirRanges() {
    let text = "She said “don’t worry.” In 1999, $2 million."
    let out = SynthesizedWordTiming.align(
        text: text,
        words: [
            .init(text: "She", start: 0, end: 0.2), .init(text: "said", start: 0.2, end: 0.4),
            .init(text: "“don’t", start: 0.4, end: 0.7), .init(text: "worry.”", start: 0.7, end: 1.0),
            .init(text: "In", start: 1.0, end: 1.1), .init(text: "1999,", start: 1.1, end: 1.6),
            .init(text: "$2 million.", start: 1.6, end: 2.4),
        ], duration: 2.5)
    #expect(out.map { sub(text, $0.range) } == ["She", "said", "don’t", "worry", "In", "1999", "$2 million"])
    #expect(out.map(\.word) == ["She", "said", "don’t", "worry", "In", "1999", "$2 million"])
}

@Test func timesNeverPassTheEndOfTheAudio() {
    let text = "The end."
    let out = SynthesizedWordTiming.align(
        text: text,
        words: [
            .init(text: "The", start: 7.04, end: 7.11), .init(text: "end.", start: 7.11, end: 8.31),
        ], duration: 8.08)
    #expect(out.map(\.end) == [7.11, 8.08])
    for w in out { #expect(w.start <= 8.08 && w.end <= 8.08) }
}

@Test func synthesizedWordsMatchWholeWordsOnly() {
    let text = "I have 2 cats near the network"
    let out = SynthesizedWordTiming.align(
        text: text,
        words: [
            .init(text: "I", start: 0, end: 0.1), .init(text: "have", start: 0.1, end: 0.3),
            .init(text: "two", start: 0.3, end: 0.5), .init(text: "cats", start: 0.5, end: 0.8),
            .init(text: "near", start: 0.8, end: 1.0), .init(text: "the", start: 1.0, end: 1.1),
            .init(text: "network", start: 1.1, end: 1.5),
        ], duration: 1.6)
    #expect(out.map { sub(text, $0.range) } == ["I", "have", "2", "cats", "near", "the", "network"])
    #expect(out[3].start == 0.5)
    #expect(out[6].start == 1.1)
}

@Test func aSynthesizedWordFarAheadDoesNotMoveTheCursor() {
    let filler = String(repeating: "lorem ipsum ", count: 300)
    let text = "I have 2 cats. " + filler + "Then two dogs came."
    let out = SynthesizedWordTiming.align(
        text: text,
        words: [
            .init(text: "I", start: 0, end: 0.1), .init(text: "have", start: 0.1, end: 0.3),
            .init(text: "two", start: 0.3, end: 0.5), .init(text: "cats.", start: 0.5, end: 0.8),
        ], duration: 100)
    let cats = out.first { sub(text, $0.range) == "cats" }
    #expect(cats?.start == 0.5)
    #expect(cats?.range.location == 9)
}

@Test func aBookLengthTextAlignsInLinearTime() {
    let count = 40_000
    let text = (0..<count).map { "w\($0)" }.joined(separator: " ")
    let words = (0..<count).filter { $0 % 2 == 0 }.map {
        SynthesizedWord(text: "w\($0)", start: Double($0), end: Double($0) + 0.5)
    }
    let clock = ContinuousClock()
    var out: [TimedTextWord] = []
    let elapsed = clock.measure {
        out = SynthesizedWordTiming.align(text: text, words: words, duration: Double(count))
    }
    #expect(out.count == count)
    #expect(elapsed < .seconds(5))
}

@Test func groupsWithoutAnchorsStayDarkAndLaterRepeatedWordsUseTheirOwnRange() {
    let phrase = "“Hello,” again!"
    let prefix = "🛶 " + phrase + " "
    for words in [[], [SynthesizedWord(text: "different", start: 0, end: 1)]] {
        #expect(SynthesizedWordTiming.alignGroup(text: prefix, offset: 0, words: words, start: 0, end: 2).isEmpty)
    }
    let group = SynthesizedWordTiming.alignGroup(
        text: phrase, offset: prefix.utf16.count, words: [.init(text: "“Hello,”", start: 1, end: 3)], start: 2, end: 4)
    #expect(group.map(\.word) == ["Hello", "again"])
    #expect(group.map(\.start) == [2, 3])
    #expect(group.map(\.end) == [3, 4])
    #expect(group.first?.range.location == prefix.utf16.count + 1)
    #expect(group.map { sub(prefix + phrase, $0.range) } == ["Hello", "again"])
}
