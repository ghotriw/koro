import Foundation

/// Where the user is in an entry: a place in its displayed text, and the seconds in the audio they were
/// measured in. Playback, generation, sync and restore all choose and convert positions here; see
/// "Position and progress" in docs/books-plan.md.
///
/// Word timings and the displayed text are passed as closures: they are costly to load, and most calls don't
/// need them.
nonisolated struct ReadingPosition: Equatable {
    /// UTF-16 offset in the displayed text; the text's length is the end.
    var textOffset: Int?
    var textOffsetUpdatedAt: Date?
    var seconds: TimeInterval?
    var secondsUpdatedAt: Date?
    /// The audio `seconds` were measured in:
    /// - a hash: that audio;
    /// - nil: the audio the entry has. Positions saved here before the field existed, or before the audio was
    ///   hashed; `nameAudio` replaces it before the entry takes other audio.
    /// - `unidentifiedAudio`: audio that cannot be named, so the seconds are used with none.
    /// Without seconds it means nothing and is nil.
    var audioHash: String?
    /// The text identity `textOffset` was made in (projection version and `renderedTextHash`). It travels with the
    /// offset: taken, kept and cleared together with it. Nil where no projection has named it yet.
    var textProjectionVersion: Int? = nil
    var textHash: String? = nil

    static let unidentifiedAudio = ""

    /// The audio of a peer's seconds. A peer built before positions named their audio means its record's
    /// audio; one that has not hashed it yet cannot name it, and nil would claim the audio here.
    static func audioHash(ofPeerPosition positionHash: String?, recordHash: String?) -> String {
        positionHash ?? recordHash ?? unidentifiedAudio
    }

    /// Whether `seconds` can be used with the audio that has this hash.
    func secondsBelong(to hash: String?) -> Bool {
        seconds != nil && audioHash != Self.unidentifiedAudio && (audioHash == nil || audioHash == hash)
    }

    /// Says which audio the seconds were measured in, while it is still the entry's.
    mutating func nameAudio(_ current: String?) {
        if seconds != nil, audioHash == nil { audioHash = current ?? Self.unidentifiedAudio }
    }

    // MARK: - Choosing

    /// Where playback of the audio with `hash` starts; nil means the beginning.
    func start(audioHash hash: String?, words: () -> [WordToken], text: () -> String) -> TimeInterval? {
        let usable = secondsBelong(to: hash) ? seconds : nil
        guard let textOffset else { return usable }
        if let usable, !textIsNewer { return usable }
        // Nothing is left to hear, so it starts over.
        if textOffset >= text().utf16.count { return nil }
        return Self.time(of: textOffset, in: words()) ?? usable
    }

    // MARK: - Changing

    /// The user listened to `time` of the audio. Without timings the earlier text position stays.
    mutating func record(
        seconds time: TimeInterval, at date: Date, audioHash hash: String?, duration: TimeInterval?,
        words: () -> [WordToken], text: () -> String
    ) {
        seconds = time
        secondsUpdatedAt = date
        audioHash = hash
        let words = words()
        guard !words.isEmpty else { return }
        // As close to the end as playback from the start allows.
        // Where the timings stop short of the text, the end of the audio says nothing about the rest of it.
        if let duration, time >= duration - 0.5, Self.reachEnd(words, of: text()) {
            textOffset = text().utf16.count
        } else {
            textOffset = Self.offset(at: time, in: words, text: text)
        }
        textOffsetUpdatedAt = date
        nameTextIdentity(nil, nil)
    }

    /// Brings the text position up to the seconds, while their audio and its timings are still here. A text
    /// position as recent as the seconds is kept: converting it again could move it, as engines split words
    /// differently.
    /// - Parameter timingsChanged: the same audio has new timings, which may place an equally recent position
    ///   better, such as beyond where the earlier ones stopped.
    mutating func deriveText(
        audioHash hash: String?, timingsChanged: Bool = false, words: () -> [WordToken], text: () -> String
    ) {
        guard let seconds, secondsBelong(to: hash) else { return }
        if let textOffset {
            let secondsDate = secondsUpdatedAt ?? .distantPast
            let textDate = textOffsetUpdatedAt ?? .distantPast
            // The end was told by the audio's duration, which the timings cannot improve on.
            guard
                secondsDate > textDate
                    || (timingsChanged && secondsDate == textDate && textOffset < text().utf16.count)
            else { return }
        }
        guard let offset = Self.offset(at: seconds, in: words(), text: text) else { return }
        textOffset = offset
        textOffsetUpdatedAt = secondsUpdatedAt
        nameTextIdentity(nil, nil)
    }

    /// Settles the seconds for the audio with `hash` that was just installed. They keep the date of the
    /// user's action: replacing audio is not progress through the text.
    mutating func settle(audioHash hash: String, words: () -> [WordToken], text: () -> String) {
        // Seconds written during the installation without a hash are for the new audio.
        if secondsBelong(to: hash), !textIsNewer {
            audioHash = hash
            return
        }
        // At the end there are no seconds to give: playback starts over.
        if let textOffset, textOffset < text().utf16.count, let time = Self.time(of: textOffset, in: words()) {
            seconds = time
            secondsUpdatedAt = textOffsetUpdatedAt
            audioHash = hash
        } else if !secondsBelong(to: hash) {
            clearSeconds()
        }
    }

    /// Before the audio with `hash` takes over: drops seconds that have no way into it, so that even older
    /// ones measured in it can be taken.
    mutating func dropSecondsThatCannotFollow(to hash: String) {
        if audioHash != hash { clearSeconds() }
    }

    /// Takes a peer's or a backup's position where it is newer.
    /// - Parameters:
    ///   - takesText: the other copy has the same text, so its offset means the same here.
    ///   - hash: the local audio's hash.
    mutating func merge(_ other: ReadingPosition, takesText: Bool, audioHash hash: String?) {
        // Sync merges the pending record again when its audio is installed. Until then, keep the
        // current audio's exact seconds even if the peer has a newer position in different audio.
        if other.secondsBelong(to: hash), let date = other.secondsUpdatedAt {
            let localDate = secondsUpdatedAt ?? .distantPast
            if date > localDate || (date == localDate && !secondsBelong(to: hash)) {
                seconds = other.seconds
                secondsUpdatedAt = date
                audioHash = other.audioHash
            }
        }
        if takesText, let offset = other.textOffset, let date = other.textOffsetUpdatedAt,
            date > (textOffsetUpdatedAt ?? .distantPast)
        {
            textOffset = offset
            textOffsetUpdatedAt = date
            textProjectionVersion = other.textProjectionVersion
            textHash = other.textHash
        }
    }

    /// Sets the identity of an offset this device just computed. Until a projection names it (step 2 of
    /// `docs/books-library.md`) it is unknown, never the identity of an older offset.
    mutating func nameTextIdentity(_ version: Int?, _ hash: String?) {
        textProjectionVersion = version
        textHash = hash
    }

    mutating func clearSeconds() {
        seconds = nil
        secondsUpdatedAt = nil
        audioHash = nil
    }

    mutating func clearText() {
        textOffset = nil
        textOffsetUpdatedAt = nil
        nameTextIdentity(nil, nil)
    }

    private var textIsNewer: Bool {
        textOffset != nil && (textOffsetUpdatedAt ?? .distantPast) > (secondsUpdatedAt ?? .distantPast)
    }

    // MARK: - Converting

    /// The text offset of the word spoken at `time`, or of the last one before it. Past the last word it is
    /// the end of the text, if the timings get that far.
    static func offset(at time: TimeInterval, in words: [WordToken], text: () -> String) -> Int? {
        guard let end = words.map(\.endTime).max() else { return nil }
        if time >= end {
            let text = text()
            if reachEnd(words, of: text) { return text.utf16.count }
        }
        return words.last { $0.startTime <= time }?.nsRange.location ?? 0
    }

    /// Whether no word of the text is left after the last timed one.
    private static func reachEnd(_ words: [WordToken], of text: String) -> Bool {
        let text = text as NSString
        let covered = words.map { NSMaxRange($0.nsRange) }.max() ?? 0
        return covered >= text.length || text.substring(from: covered).rangeOfCharacter(from: .alphanumerics) == nil
    }

    /// When the word at `offset` is spoken: the one containing it, or the nearest following one, or the
    /// nearest preceding one.
    static func time(of offset: Int, in words: [WordToken]) -> TimeInterval? {
        if let word = words.first(where: { NSLocationInRange(offset, $0.nsRange) }) { return word.startTime }
        let following = words.filter { $0.nsRange.location > offset }.min { $0.nsRange.location < $1.nsRange.location }
        return (following ?? words.max { $0.nsRange.location < $1.nsRange.location })?.startTime
    }
}

// MARK: - Entry

nonisolated extension Entry {
    var position: ReadingPosition {
        get {
            ReadingPosition(
                textOffset: textOffset, textOffsetUpdatedAt: textOffsetUpdatedAt, seconds: lastPosition,
                secondsUpdatedAt: lastPositionUpdatedAt, audioHash: lastPositionAudioHash,
                textProjectionVersion: textOffsetProjectionVersion, textHash: textOffsetTextHash)
        }
        set {
            // An unchanged value is not written again: that would mark the entry as edited.
            if textOffset != newValue.textOffset { textOffset = newValue.textOffset }
            if textOffsetUpdatedAt != newValue.textOffsetUpdatedAt {
                textOffsetUpdatedAt = newValue.textOffsetUpdatedAt
            }
            if textOffsetProjectionVersion != newValue.textProjectionVersion {
                textOffsetProjectionVersion = newValue.textProjectionVersion
            }
            if textOffsetTextHash != newValue.textHash { textOffsetTextHash = newValue.textHash }
            if lastPosition != newValue.seconds { lastPosition = newValue.seconds }
            if lastPositionUpdatedAt != newValue.secondsUpdatedAt { lastPositionUpdatedAt = newValue.secondsUpdatedAt }
            if lastPositionAudioHash != newValue.audioHash { lastPositionAudioHash = newValue.audioHash }
        }
    }

    var words: [WordToken] {
        tokens.flatMap { try? JSONDecoder().decode([WordToken].self, from: $0) } ?? []
    }

    var displayedText: String { MarkdownTextHelper.cleanText(from: body) }

    /// - Parameter words: the entry's timings, when the caller has them decoded already.
    func startTime(words decoded: [WordToken]? = nil) -> TimeInterval? {
        startTime(words: { decoded ?? words }, text: { displayedText })
    }

    /// - Parameters:
    ///   - words: the entry's timings, asked for only when the position needs them. A caller that does this often
    ///     keeps them decoded.
    ///   - text: the displayed text, likewise.
    func startTime(words: () -> [WordToken], text: () -> String) -> TimeInterval? {
        position.start(audioHash: audioHash, words: words, text: text)
    }

    func recordPosition(seconds: TimeInterval, duration: TimeInterval?, at date: Date = .now) {
        recordPosition(seconds: seconds, duration: duration, at: date, words: { words }, text: { displayedText })
    }

    /// - Parameters:
    ///   - words: the entry's timings, asked for only when the position needs them.
    ///   - text: the displayed text, likewise.
    func recordPosition(
        seconds: TimeInterval, duration: TimeInterval?, at date: Date = .now, words: () -> [WordToken],
        text: () -> String
    ) {
        position.record(
            seconds: seconds, at: date, audioHash: audioHash, duration: duration, words: words, text: text)
    }

    /// Brings the text position up to the seconds. Call only while the entry's audio, timings and text belong
    /// together: before the audio is replaced, and once new seconds or timings have arrived.
    func keepPlaceAsText() {
        position.deriveText(audioHash: audioHash, words: { words }, text: { displayedText })
    }

    /// As `keepPlaceAsText`, after the timings of the same audio may have changed from `previous`.
    func keepPlaceAsText(previousTimings previous: Data?) {
        position.deriveText(
            audioHash: audioHash, timingsChanged: previous != tokens, words: { words }, text: { displayedText })
    }

    /// Changes the text. A text position in other displayed text points nowhere.
    func replaceBody(_ newBody: String) {
        let old = MarkdownTextHelper.cleanText(from: body)
        body = newBody
        if !old.utf16.elementsEqual(MarkdownTextHelper.cleanText(from: newBody).utf16) {
            position.clearText()
        }
    }
}
