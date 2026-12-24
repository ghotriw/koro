import BookImport
import Foundation

/// Where the user is in an entry: a place in its displayed text, and the seconds in the audio they were
/// measured in. Playback, generation, sync and restore all choose and convert positions here; see
/// "Position and progress" in docs/books-plan.md.
///
/// Word timings and the text projection are passed as closures: they are costly to load, and most calls don't
/// need them. Timings are the current ones only: a caller passes none for timings of another text identity.
public nonisolated struct ReadingPosition: Equatable, Sendable {
    /// UTF-16 offset in the entry's projected text; the text's length is the end.
    public var textOffset: Int?
    public var textOffsetUpdatedAt: Date?
    public var seconds: TimeInterval?
    public var secondsUpdatedAt: Date?
    /// The audio `seconds` were measured in:
    /// - a hash: that audio;
    /// - nil: the audio the entry has. Positions saved here before the field existed, or before the audio was
    ///   hashed; `nameAudio` replaces it before the entry takes other audio.
    /// - `unidentifiedAudio`: audio that cannot be named, so the seconds are used with none.
    /// Without seconds it means nothing and is nil.
    public var audioHash: String?
    /// The text identity `textOffset` was made in (projection version and `renderedTextHash`). It travels with the
    /// offset: taken, kept and cleared together with it. Nil where no projection has named it yet.
    public var textProjectionVersion: Int? = nil
    public var textHash: String? = nil

    public init(
        textOffset: Int? = nil, textOffsetUpdatedAt: Date? = nil, seconds: TimeInterval? = nil,
        secondsUpdatedAt: Date? = nil, audioHash: String? = nil, textProjectionVersion: Int? = nil,
        textHash: String? = nil
    ) {
        self.textOffset = textOffset
        self.textOffsetUpdatedAt = textOffsetUpdatedAt
        self.seconds = seconds
        self.secondsUpdatedAt = secondsUpdatedAt
        self.audioHash = audioHash
        self.textProjectionVersion = textProjectionVersion
        self.textHash = textHash
    }

    static let unidentifiedAudio = ""

    /// The audio of a peer's seconds. A peer built before positions named their audio means its record's
    /// audio; one that has not hashed it yet cannot name it, and nil would claim the audio here.
    public static func audioHash(ofPeerPosition positionHash: String?, recordHash: String?) -> String {
        positionHash ?? recordHash ?? unidentifiedAudio
    }

    /// Whether `seconds` can be used with the audio that has this hash.
    public func secondsBelong(to hash: String?) -> Bool {
        seconds != nil && audioHash != Self.unidentifiedAudio && (audioHash == nil || audioHash == hash)
    }

    /// Says which audio the seconds were measured in, while it is still the entry's.
    public mutating func nameAudio(_ current: String?) {
        if seconds != nil, audioHash == nil { audioHash = current ?? Self.unidentifiedAudio }
    }

    // MARK: - Choosing

    /// Where playback of the audio with `hash` starts; nil means the beginning.
    public func start(audioHash hash: String?, isBook: Bool, words: () -> [WordToken], text: () -> TextProjection)
        -> TimeInterval?
    {
        let usable = secondsBelong(to: hash) ? seconds : nil
        guard let textOffset else { return usable }
        if let usable, !textIsNewer { return usable }
        // Nothing is left to hear, so it starts over.
        if textOffset >= text().text.utf16.count { return nil }
        return Self.resumeTime(of: textOffset, in: words(), includeLeadIn: isBook) ?? usable
    }

    // MARK: - Changing

    /// The user listened to `time` of the audio. Without timings the earlier text position stays.
    public mutating func record(
        seconds time: TimeInterval, at date: Date, audioHash hash: String?, duration: TimeInterval?,
        words: () -> [WordToken], text: () -> TextProjection
    ) {
        seconds = time
        secondsUpdatedAt = date
        audioHash = hash
        let words = words()
        guard !words.isEmpty else { return }
        // As close to the end as playback from the start allows.
        // Where the timings stop short of the text, the end of the audio says nothing about the rest of it.
        let projection = text()
        if let duration, time >= duration - 0.5, Self.reachEnd(words, of: projection.text) {
            textOffset = projection.text.utf16.count
        } else {
            textOffset = Self.offset(at: time, in: words, text: { projection })
        }
        textOffsetUpdatedAt = date
        nameTextIdentity(projection.identity)
    }

    /// The user read to `offset` in the text with `identity`, playing nothing. Only the text position changes: it is
    /// newer than the seconds, so audio starts there.
    mutating func readTo(_ offset: Int, at date: Date, identity: TextIdentity) {
        textOffset = offset
        textOffsetUpdatedAt = date
        nameTextIdentity(identity)
    }

    /// Brings the text position up to the seconds, while their audio and its timings are still here. A text
    /// position as recent as the seconds is kept: converting it again could move it, as engines split words
    /// differently.
    /// - Parameter timingsChanged: the same audio has new timings, which may place an equally recent position
    ///   better, such as beyond where the earlier ones stopped.
    mutating func deriveText(
        audioHash hash: String?, timingsChanged: Bool = false, words: () -> [WordToken], text: () -> TextProjection
    ) {
        guard let seconds, secondsBelong(to: hash) else { return }
        if let textOffset {
            let secondsDate = secondsUpdatedAt ?? .distantPast
            let textDate = textOffsetUpdatedAt ?? .distantPast
            // The end was told by the audio's duration, which the timings cannot improve on.
            guard
                secondsDate > textDate
                    || (timingsChanged && secondsDate == textDate && textOffset < text().text.utf16.count)
            else { return }
        }
        let projection = text()
        guard let offset = Self.offset(at: seconds, in: words(), text: { projection }) else { return }
        textOffset = offset
        textOffsetUpdatedAt = secondsUpdatedAt
        nameTextIdentity(projection.identity)
    }

    /// Settles the seconds for the audio with `hash` that was just installed. They keep the date of the
    /// user's action: replacing audio is not progress through the text.
    mutating func settle(audioHash hash: String, isBook: Bool, words: () -> [WordToken], text: () -> TextProjection) {
        // Seconds written during the installation without a hash are for the new audio.
        if secondsBelong(to: hash), !textIsNewer {
            audioHash = hash
            return
        }
        // At the end there are no seconds to give: playback starts over.
        if let textOffset, textOffset < text().text.utf16.count,
            let time = Self.resumeTime(of: textOffset, in: words(), includeLeadIn: isBook)
        {
            seconds = time
            secondsUpdatedAt = textOffsetUpdatedAt
            audioHash = hash
        } else if !secondsBelong(to: hash) {
            clearSeconds()
        }
    }

    /// Before the audio with `hash` takes over: drops seconds that have no way into it, so that even older
    /// ones measured in it can be taken.
    public mutating func dropSecondsThatCannotFollow(to hash: String) {
        if audioHash != hash { clearSeconds() }
    }

    /// Takes a peer's or a backup's position where it is newer.
    /// - Parameters:
    ///   - takesText: the other copy's offset was made in the text identity this entry has now (`fits`), so it
    ///     means the same here.
    ///   - hash: the local audio's hash.
    public mutating func merge(_ other: ReadingPosition, takesText: Bool, audioHash hash: String?) {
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

    /// The identity of the text `textOffset` was made in; nil when it is unknown.
    public var textIdentity: TextIdentity? { TextIdentity(version: textProjectionVersion, hash: textHash) }

    /// Whether `textOffset` was made in `identity`, so it can be applied to that text. An offset of an unknown
    /// identity fits nothing.
    public func fits(_ identity: TextIdentity?) -> Bool {
        textOffset != nil && textIdentity != nil && textIdentity == identity
    }

    /// Sets the identity of an offset this device just computed. Unknown (nil) is never the identity of an
    /// older offset.
    mutating func nameTextIdentity(_ identity: TextIdentity?) {
        textProjectionVersion = identity?.version
        textHash = identity?.hash
    }

    mutating func clearSeconds() {
        seconds = nil
        secondsUpdatedAt = nil
        audioHash = nil
    }

    public mutating func clearText() {
        textOffset = nil
        textOffsetUpdatedAt = nil
        nameTextIdentity(nil)
    }

    private var textIsNewer: Bool {
        textOffset != nil && (textOffsetUpdatedAt ?? .distantPast) > (secondsUpdatedAt ?? .distantPast)
    }

    // MARK: - Converting

    /// The text offset of the word spoken at `time`, or of the last one before it. Past the last word it is
    /// the end of the text, if the timings get that far.
    public static func offset(at time: TimeInterval, in words: [WordToken], text: () -> TextProjection) -> Int? {
        guard let end = words.map(\.endTime).max() else { return nil }
        if time >= end {
            let text = text().text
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

    /// Where audio resumes for a saved text place: the time of the word there, except that the start of a book chapter
    /// is the start of the audio, whether or not a pause comes before the first word. A word the user chose is
    /// `time(of:)`.
    public static func resumeTime(of offset: Int, in words: [WordToken], includeLeadIn: Bool) -> TimeInterval? {
        guard !words.isEmpty else { return nil }
        return includeLeadIn && offset == 0 ? 0 : time(of: offset, in: words)
    }

    /// When the word at `offset` is spoken: the one containing it, or the nearest following one, or the
    /// nearest preceding one.
    public static func time(of offset: Int, in words: [WordToken]) -> TimeInterval? {
        if let word = words.first(where: { NSLocationInRange(offset, $0.nsRange) }) { return word.startTime }
        let following = words.filter { $0.nsRange.location > offset }.min { $0.nsRange.location < $1.nsRange.location }
        return (following ?? words.max { $0.nsRange.location < $1.nsRange.location })?.startTime
    }
}

// MARK: - Entry

nonisolated extension Entry {
    public var position: ReadingPosition {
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

    /// The current word timings: those made for this text. Timings of another text identity count as absent.
    public var words: [WordToken] {
        guard timingsAreCurrent else { return [] }
        return tokens.flatMap { try? JSONDecoder().decode([WordToken].self, from: $0) } ?? []
    }

    /// - Parameter words: the entry's timings, when the caller has them decoded already.
    public func startTime(words decoded: [WordToken]? = nil) -> TimeInterval? {
        startTime(words: { decoded ?? words }, text: { projection })
    }

    /// - Parameters:
    ///   - words: the entry's timings, asked for only when the position needs them. A caller that does this often
    ///     keeps them decoded.
    ///   - text: the text projection, likewise.
    public func startTime(words: () -> [WordToken], text: () -> TextProjection) -> TimeInterval? {
        position.start(audioHash: audioHash, isBook: folder?.kind == .book, words: words, text: text)
    }

    public func recordPosition(seconds: TimeInterval, duration: TimeInterval?, at date: Date = .now) {
        recordPosition(seconds: seconds, duration: duration, at: date, words: { words }, text: { projection })
    }

    /// - Parameters:
    ///   - words: the entry's timings, asked for only when the position needs them.
    ///   - text: the text projection, likewise.
    public func recordPosition(
        seconds: TimeInterval, duration: TimeInterval?, at date: Date = .now, words: () -> [WordToken],
        text: () -> TextProjection
    ) {
        position.record(
            seconds: seconds, at: date, audioHash: audioHash, duration: duration, words: words, text: text)
    }

    /// The visible place of an entry that is read, not played: saves it with the identity of the text on screen.
    public func recordReadingPlace(offset: Int, at date: Date = .now) {
        position.readTo(max(0, min(offset, projection.text.utf16.count)), at: date, identity: textIdentity)
    }

    /// The place is the start of the chapter: playback came to it from the previous chapter of a book, whatever
    /// the listener left here earlier.
    public func restartPlace(at date: Date = .now) {
        position.clearSeconds()
        position.readTo(0, at: date, identity: textIdentity)
    }

    /// Where an entry without audio opens: its saved text position, when it was made in the text on screen.
    public var readingPlace: Int? {
        let saved = position
        return saved.fits(textIdentity) ? saved.textOffset : nil
    }

    /// Where a place made in the text with `identity` is now: itself in the same text, else the place that came with the
    /// new text, else carried over the last edit, or to its start when the edit touched the place. Nil when unknown.
    public func currentOffset(of offset: Int, madeIn identity: TextIdentity) -> Int? {
        if identity == textIdentity { return offset }
        if let readingPlace { return readingPlace }
        guard let edit = lastTextEdit, edit.from == identity else { return nil }
        return edit.map(NSRange(location: offset, length: 0))?.location ?? edit.prefix
    }

    /// Brings the text position up to the seconds. Call only while the entry's audio, timings and text belong
    /// together: before the audio is replaced, and once new seconds or timings have arrived.
    public func keepPlaceAsText() {
        position.deriveText(audioHash: audioHash, words: { words }, text: { projection })
    }

    /// As `keepPlaceAsText`, after the timings of the same audio may have changed from `previous`.
    public func keepPlaceAsText(previousTimings previous: Data?) {
        position.deriveText(
            audioHash: audioHash, timingsChanged: previous != tokens, words: { words }, text: { projection })
    }

    /// Changes the text and records its identity. A text position made in another text points nowhere; a change
    /// of formatting that keeps the text keeps it. Timings of the old text become stale on their own: their
    /// identity no longer matches.
    public func replaceBody(_ newBody: String) {
        let oldProjection = projection
        let old = textIdentity
        body = newBody
        recordBodyIdentity()
        if textIdentity != old {
            position.clearText()
            lastTextEdit = TextEdit(from: old, old: oldProjection.text, new: projection.text)
        }
    }
}
