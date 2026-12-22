import BookImport
import Foundation
import SwiftData
import Testing

@testable import Koro

/// The rules of "Position and progress" in docs/books-plan.md, and the ways audio and text change.
@MainActor
@Suite struct ReadingPositionTests {
    @Test func newAudioContinuesAtTheSameWordAndKeepsTheDate() throws {
        let device = try Device()
        defer { device.cleanUp() }
        device.listen(to: 2.4, at: earlier)

        try device.install("B", speed: 2)

        #expect(device.entry.textOffset == 8)
        #expect(device.entry.lastPosition == 4)
        #expect(device.entry.lastPositionUpdatedAt == earlier)
        #expect(device.entry.textOffsetUpdatedAt == earlier)
        #expect(device.entry.lastPositionAudioHash == sha("B"))
    }

    @Test func aCollectionKeepsTheFirstWordTimingAtTextOffsetZero() throws {
        let device = try Device()
        defer { device.cleanUp() }
        let collection = Folder(name: "Collection")
        device.context.insert(collection)
        device.entry.folder = collection
        try device.install("B", words: [word("one two three", at: 0, from: 0.8)])

        device.entry.recordReadingPlace(offset: 0)
        #expect(device.entry.startTime() == 0.8)
        try device.install("C", words: [word("one two three", at: 0, from: 0.6)])
        #expect(device.entry.lastPosition == 0.6)
    }

    @Test func aChosenFirstWordStillStartsAtItsOwnTimeAndTheStartOfTheTextAtZero() {
        let words = [word("one two three", at: 0, from: 0.8)]

        #expect(ReadingPosition.time(of: 0, in: words) == 0.8)
        #expect(ReadingPosition.resumeTime(of: 0, in: words, includeLeadIn: true) == 0)
        #expect(ReadingPosition.resumeTime(of: 3, in: words, includeLeadIn: true) == 0.8)
        #expect(ReadingPosition.resumeTime(of: 0, in: [], includeLeadIn: true) == nil)
    }

    /// Engines split words differently; converting back and forth would creep.
    @Test func voiceChangesWithoutListeningDoNotMoveThePlace() throws {
        let device = try Device()
        defer { device.cleanUp() }
        device.listen(to: 2.4, at: earlier)

        try device.install("B", words: [word("one two", at: 0, from: 0), word("three", at: 8, from: 3)])
        try device.install("C", words: [word("one two three", at: 0, from: 0)])
        try device.install("D", speed: 1)

        #expect(device.entry.textOffset == 8)
        #expect(device.entry.lastPosition == 2)
    }

    @Test(arguments: [("A", 2.5), ("other", 2.0)])
    func equalDatesUseSecondsOnlyForTheirAudio(audio: String, start: TimeInterval) throws {
        let device = try Device()
        defer { device.cleanUp() }
        device.listen(to: 2.5, at: earlier)
        device.entry.audioHash = sha(audio)
        // The timings follow the audio that is there: this is a position question, not a timings one.
        device.entry.tokensAudioHash = sha(audio)

        #expect(device.entry.startTime() == start)
    }

    @Test func sameAudioWithOtherTimingsKeepsTheExactSeconds() throws {
        let device = try Device()
        defer { device.cleanUp() }
        device.listen(to: 2.4, at: earlier)

        try device.install("A", words: [word("one two three", at: 0, from: 0)])

        #expect(device.entry.lastPosition == 2.4)
    }

    @Test func removedAudioLeavesThePlaceForTheNext() throws {
        let device = try Device()
        defer { device.cleanUp() }
        // A position saved by an earlier version of the app: seconds alone.
        device.entry.lastPosition = 1.5
        device.entry.lastPositionUpdatedAt = earlier

        AudioLibrary.removeAudio(from: device.entry)
        device.entry.tokens = nil

        #expect(device.entry.lastPosition == nil)
        #expect(device.entry.textOffset == 4)

        try device.install("B", speed: 3)

        #expect(device.entry.lastPosition == 3)
    }

    @Test func audioWithoutTimingsIsRefusedAndNothingMoves() throws {
        let device = try Device()
        defer { device.cleanUp() }
        device.listen(to: 2.4, at: earlier)

        #expect(throws: AudioLibrary.UnusableTimings.self) { try device.install("B", words: []) }

        #expect(device.entry.audioHash == sha("A"))
        #expect(device.entry.lastPosition == 2.4)
        #expect(device.entry.textOffset == 8)
    }

    @Test func formattingKeepsTheTextPositionAndOtherWordsClearIt() throws {
        let device = try Device()
        defer { device.cleanUp() }
        device.listen(to: 2.4, at: earlier)

        device.entry.replaceBody("one **two** three")
        #expect(device.entry.textOffset == 8)

        device.entry.replaceBody("zero one two three")
        #expect(device.entry.textOffset == nil)
        #expect(device.entry.textOffsetUpdatedAt == nil)
    }

    @Test func theEndOfTheAudioStaysTheEnd() throws {
        let device = try Device()
        defer { device.cleanUp() }
        device.entry.recordPosition(seconds: 3, duration: 3, at: earlier)
        #expect(device.entry.textOffset == device.entry.projection.text.utf16.count)

        try device.install("B", speed: 2)

        #expect(device.entry.startTime() == nil)
    }

    /// Offsets are UTF-16 offsets in the displayed text.
    @Test func offsetsCountUTF16InTheRenderedText() {
        let words = [word("📖", at: 0, from: 0), word("мир", at: 3, from: 1)]

        #expect(ReadingPosition.offset(at: 1.5, in: words, text: { .plain("📖 мир") }) == 3)
        #expect(ReadingPosition.time(of: 2, in: words) == 1)
        #expect(ReadingPosition.time(of: 5, in: words) == 1)
        #expect(Entry(title: "", body: "📖 **мир**").projection.text.utf16.count == 6)
    }

    @Test func regenerationDuringPlaybackKeepsThePlayersPlace() throws {
        let device = try Device()
        defer { device.cleanUp() }
        let session = PlaybackSession(context: device.context, publishesNowPlaying: false)
        session.prepare(device.entry.id)
        session.seek(to: 2.4)

        try device.install("B", speed: 0.25)

        #expect(device.entry.textOffset == 8)
        #expect(session.currentTime == 0.5)
    }

    // MARK: - Partial timings

    @Test func theLastTimedWordIsNotTheEndOfTheText() throws {
        let device = try Device()
        defer { device.cleanUp() }
        try device.install("A", words: Array(timings(speed: 1).prefix(2)))

        // Past the timings, then at the end of the audio.
        device.listen(to: 2.5, at: earlier)
        #expect(device.entry.textOffset == 4)
        device.entry.recordPosition(seconds: 3, duration: 3, at: later)
        #expect(device.entry.textOffset == 4)

        try device.install("B", speed: 2)

        #expect(device.entry.startTime() == 2)
    }

    @Test func punctuationAfterTheLastWordIsPartOfTheEnd() {
        #expect(ReadingPosition.offset(at: 5, in: timings(speed: 1), text: { .plain("one two three…") }) == 14)
    }

    // MARK: - Fresher seconds

    @Test func fresherSecondsFromAnOlderPeerMoveTheTextPosition() throws {
        let (mac, phone) = try pair()
        defer {
            mac.cleanUp()
            phone.cleanUp()
        }
        phone.listen(to: 0.5, at: earlier)
        mac.entry.lastPosition = 2.5
        mac.entry.lastPositionUpdatedAt = later

        try phone.merge(mac.manifest())

        #expect(phone.entry.textOffset == 8)
        #expect(phone.entry.textOffsetUpdatedAt == later)
    }

    @Test func secondsReachTheTextWhenTimingsArrive() throws {
        let (mac, phone) = try pair()
        defer {
            mac.cleanUp()
            phone.cleanUp()
        }
        phone.entry.tokens = nil
        phone.listen(to: 2.5, at: earlier)
        #expect(phone.entry.textOffset == nil)

        try phone.sync(from: mac)

        #expect(phone.entry.textOffset == 8)
        #expect(phone.entry.textOffsetUpdatedAt == earlier)
    }

    @Test func fullerTimingsPlaceAnEquallyRecentPositionAgain() throws {
        let (mac, phone) = try pair()
        defer {
            mac.cleanUp()
            phone.cleanUp()
        }
        phone.entry.setTimings(
            try JSONEncoder().encode(Array(timings(speed: 1).prefix(2))), for: phone.entry.projection)
        phone.listen(to: 2.5, at: earlier)
        #expect(phone.entry.textOffset == 4)

        try phone.sync(from: mac)

        #expect(phone.entry.textOffset == 8)
        #expect(phone.entry.lastPosition == 2.5)
    }

    @Test func realignedAudioPlacesTheSamePositionAgain() throws {
        let device = try Device()
        defer { device.cleanUp() }
        try device.install("A", words: Array(timings(speed: 1).prefix(2)))
        device.listen(to: 2.5, at: earlier)

        try device.install("A", speed: 1)

        #expect(device.entry.textOffset == 8)
        #expect(device.entry.lastPosition == 2.5)
    }

    // MARK: - The audio of a position

    @Test func secondsOfUnidentifiedAudioAreUsedWithNone() {
        let unnamed = ReadingPosition.audioHash(ofPeerPosition: nil, recordHash: nil)
        var position = ReadingPosition(seconds: 1, audioHash: unnamed)
        #expect(!position.secondsBelong(to: nil))
        #expect(!position.secondsBelong(to: unnamed))

        position.audioHash = nil
        #expect(position.secondsBelong(to: "any"))
        position.nameAudio("A")
        #expect(!position.secondsBelong(to: "B"))
    }

    @Test func unidentifiedSecondsKeepLocalPlaybackButAllowNewerText() throws {
        let (mac, phone) = try pair()
        defer {
            mac.cleanUp()
            phone.cleanUp()
        }
        phone.entry.tokens = nil
        phone.listen(to: 1.5, at: earlier)
        mac.entry.audioHash = nil
        mac.entry.lastPosition = 2.5
        mac.entry.lastPositionUpdatedAt = later

        try phone.merge(mac.manifest())
        #expect(phone.entry.startTime() == 1.5)
        #expect(phone.entry.lastPositionUpdatedAt == earlier)
        #expect(phone.entry.lastPositionAudioHash == sha("A"))

        mac.entry.textOffset = 8
        mac.entry.textOffsetUpdatedAt = later
        mac.entry.textOffsetProjectionVersion = mac.entry.textIdentity.version
        mac.entry.textOffsetTextHash = mac.entry.textIdentity.hash
        try phone.merge(mac.manifest())
        #expect(phone.entry.textOffset == 8)
        #expect(phone.entry.textOffsetUpdatedAt == later)
        #expect(phone.entry.lastPosition == 1.5)
    }

    // MARK: - Sync

    @Test func replacementUsesSecondsNewerThanTheLastTransferableTextPosition() throws {
        let (mac, phone) = try pair()
        defer {
            mac.cleanUp()
            phone.cleanUp()
        }
        phone.listen(to: 0.5, at: earlier)
        phone.entry.tokens = nil
        phone.listen(to: 2.5, at: later)
        try mac.install("B", speed: 2)
        let middle = earlier.addingTimeInterval(50)
        mac.entry.lastPosition = 3.5
        mac.entry.lastPositionUpdatedAt = middle

        try phone.sync(from: mac)

        #expect(phone.entry.startTime() == 3.5)
        #expect(phone.entry.lastPositionUpdatedAt == middle)
        #expect(phone.entry.textOffset == 4)
    }

    @Test func localAudioWithoutTimingsKeepsItsSecondsWhenThePeerLoses() throws {
        let (mac, phone) = try pair()
        defer {
            mac.cleanUp()
            phone.cleanUp()
        }
        phone.entry.tokens = nil
        phone.listen(to: 1.5, at: earlier)
        try mac.install("B", speed: 2)
        phone.entry.version = mac.entry.version + 1
        mac.entry.lastPosition = 4.5
        mac.entry.lastPositionUpdatedAt = later

        try phone.merge(mac.manifest())

        #expect(phone.entry.startTime() == 1.5)
        #expect(phone.entry.lastPositionUpdatedAt == earlier)
        #expect(phone.entry.lastPositionAudioHash == sha("A"))
    }

    @Test func theListenerStaysWhereTheyListenedLast() throws {
        let (mac, phone) = try pair()
        defer {
            mac.cleanUp()
            phone.cleanUp()
        }
        mac.listen(to: 1.5, at: earlier)
        try mac.install("B", speed: 2)
        phone.listen(to: 2.5, at: later)

        try phone.sync(from: mac)

        #expect(phone.entry.audioHash == mac.entry.audioHash)
        #expect(phone.entry.textOffset == 8)
        #expect(phone.entry.lastPosition == 4)
        #expect(phone.entry.lastPositionUpdatedAt == later)
    }

    @Test func secondsForNewAudioWaitForIt() throws {
        let (mac, phone) = try pair()
        defer {
            mac.cleanUp()
            phone.cleanUp()
        }
        phone.listen(to: 1.5, at: earlier)
        try mac.install("B", speed: 2)
        mac.listen(to: 4.5, at: later)

        // The file has not arrived: the old audio plays from the same word.
        try phone.merge(mac.manifest())
        #expect(phone.entry.lastPosition == 1.5)
        #expect(phone.entry.startTime() == 2)

        try phone.sync(from: mac)
        #expect(phone.entry.startTime() == 4.5)
    }

    @Test func newTextAndItsPositionArriveTogether() throws {
        let (mac, phone) = try pair()
        defer {
            mac.cleanUp()
            phone.cleanUp()
        }
        phone.listen(to: 2.5, at: later)
        mac.edit("zero one two three")
        mac.entry.textOffset = 5
        mac.entry.textOffsetUpdatedAt = earlier
        mac.entry.textOffsetProjectionVersion = mac.entry.textIdentity.version
        mac.entry.textOffsetTextHash = mac.entry.textIdentity.hash

        try phone.sync(from: mac)

        #expect(phone.entry.body == "zero one two three")
        #expect(phone.entry.textOffset == 5)
        #expect(phone.entry.textOffsetUpdatedAt == earlier)
    }

    @Test func aPositionInThePreviousTextIsNotApplied() throws {
        let (mac, phone) = try pair()
        defer {
            mac.cleanUp()
            phone.cleanUp()
        }
        mac.listen(to: 2.5, at: later)
        phone.edit("zero one two three")

        try phone.merge(mac.manifest())

        #expect(phone.entry.textOffset == nil)
    }

    @Test func secondsOfOtherAudioAreNotSent() throws {
        let device = try Device()
        defer { device.cleanUp() }
        device.listen(to: 2.4, at: earlier)
        device.entry.audioHash = "newer"

        let record = try #require(try device.manifest().entries.first)

        #expect(record.lastPosition == nil)
        #expect(record.lastPositionAudioHash == nil)
        #expect(record.textOffset == 8)
    }

    /// A build from before the position named its audio sends neither the hash nor a text position.
    @Test(arguments: [("A", 1.5), ("B", 2.5)])
    func anOlderPeersSecondsBelongToItsRecordsAudio(theirAudio: String, start: TimeInterval) throws {
        let (mac, phone) = try pair()
        defer {
            mac.cleanUp()
            phone.cleanUp()
        }
        phone.listen(to: 2.5, at: earlier)
        mac.entry.audioHash = sha(theirAudio)
        mac.entry.lastPosition = 1.5
        mac.entry.lastPositionUpdatedAt = later

        try phone.merge(mac.manifest())

        #expect(phone.entry.startTime() == start)
    }

    // MARK: - Backup

    @Test func newerBackupSecondsUpdateTextWithoutReplacingAudio() async throws {
        let (source, target) = try pair()
        defer {
            source.cleanUp()
            target.cleanUp()
        }
        // A backup from before text positions, with a newer listening position only.
        source.entry.lastPosition = 2.4
        source.entry.lastPositionUpdatedAt = later
        let archive = try await BackupManager.shared.createBackup(modelContext: source.context)
        defer { try? FileManager.default.removeItem(at: archive) }

        target.entry.updatedAt = later
        target.listen(to: 0.5, at: earlier)
        let originalAudio = target.entry.audioFileURL
        try await BackupManager.shared.restoreBackup(from: archive, modelContext: target.context)

        #expect(target.entry.audioFileURL == originalAudio)
        #expect(target.entry.startTime() == 2.4)
        #expect(target.entry.textOffset == 8)
        #expect(target.entry.textOffsetUpdatedAt == later)
    }

    @Test func backupCarriesTheTextPositionToOtherAudio() async throws {
        let source = try Device()
        defer { source.cleanUp() }
        source.listen(to: 2.4, at: later)
        let archive = try await BackupManager.shared.createBackup(modelContext: source.context)
        defer { try? FileManager.default.removeItem(at: archive) }

        let target = try Device(sharing: source)
        defer { target.cleanUp() }
        try target.install("B", speed: 2)
        // Older than the backup's, so the backup updates the entry and brings its audio.
        target.entry.updatedAt = .distantPast
        target.listen(to: 0.5, at: earlier)
        try await BackupManager.shared.restoreBackup(from: archive, modelContext: target.context)
        defer { AudioLibrary.removeAudio(from: target.entry) }

        #expect(target.entry.textOffset == 8)
        #expect(target.entry.lastPosition == 2.4)
        #expect(target.entry.startTime() == 2.4)
    }
}

private func sha(_ text: String) -> String { FileHashing.sha256(data: Data(text.utf8)) }

private let earlier = Date(timeIntervalSince1970: 1_800_000_000)
private let later = Date(timeIntervalSince1970: 1_800_000_100)

private func word(_ text: String, at offset: Int, from start: TimeInterval) -> WordToken {
    WordToken(
        word: text, nsRange: NSRange(location: offset, length: text.utf16.count), startTime: start,
        endTime: start + 1)
}

/// "one two three", a word every `speed` seconds.
private func timings(speed: Double) -> [WordToken] {
    [("one", 0), ("two", 4), ("three", 8)].enumerated().map { index, word in
        WordToken(
            word: word.0, nsRange: NSRange(location: word.1, length: word.0.utf16.count),
            startTime: Double(index) * speed, endTime: Double(index + 1) * speed)
    }
}

@MainActor
private func pair() throws -> (Device, Device) {
    let first = try Device()
    return (first, try Device(sharing: first))
}

/// A library with one entry that has audio "A" of three words, a second each.
@MainActor
private struct Device {
    let context: ModelContext
    let entry: Entry
    private let audio: URL

    init(sharing other: Device? = nil) throws {
        context = ModelContext(
            try ModelContainer(
                for: Folder.self, Entry.self, Tombstone.self, Note.self,
                configurations: ModelConfiguration(isStoredInMemoryOnly: true)))
        entry = Entry(
            id: other?.entry.id ?? UUID(), title: "Entry", body: "one two three", createdAt: earlier,
            updatedAt: earlier)
        entry.bodyHash = FileHashing.sha256(string: entry.body)
        audio = URL.documentsDirectory.appending(path: "\(UUID().uuidString).m4a")
        try Data("A".utf8).write(to: audio)
        entry.audioFileURL = audio
        entry.localAudioState = .available
        entry.audioHash = sha("A")
        entry.fileSize = 1
        entry.audioOrigin = SpeechInput.origin(
            textIdentity: entry.textIdentity, voice: "af_heart", speed: 1, modelVersion: "r")
        entry.setTimings(try JSONEncoder().encode(timings(speed: 1)), for: entry.projection)
        context.insert(entry)
        try context.save()
    }

    func listen(to seconds: TimeInterval, at date: Date) {
        entry.recordPosition(seconds: seconds, duration: nil, at: date)
    }

    func install(_ name: String, speed: Double) throws {
        try install(name, words: timings(speed: speed))
    }

    func install(_ name: String, words: [WordToken]) throws {
        let staged = URL.temporaryDirectory.appending(path: "\(UUID().uuidString).m4a")
        try Data(name.utf8).write(to: staged)
        try AudioLibrary.install(
            staged, as: audio, in: entry, tokens: try JSONEncoder().encode(words),
            timingsIdentity: entry.projection.identity, hash: sha(name)
        ) { _ in }
        try context.save()
    }

    func edit(_ body: String) {
        try? AudioLibrary.changeText(of: entry, to: body)
        entry.markAsUpdated()
    }

    /// As it arrives over the wire.
    func manifest() throws -> SyncManifest {
        let built = try #require(SyncManifest.build(from: context))
        return try JSONDecoder().decode(SyncManifest.self, from: JSONEncoder().encode(built))
    }

    func merge(_ manifest: SyncManifest, from peer: UUID = UUID()) throws {
        try SyncEngine.merge(published: manifest, by: peer, context: context)
    }

    /// Takes the other device's entry, with everything it asks for.
    func sync(from other: Device) throws {
        let peer = UUID()
        // The newer version wins.
        other.entry.version = max(other.entry.version, entry.version + 1)
        try other.context.save()
        let manifest = try other.manifest()
        try merge(manifest, from: peer)
        var resources = [("body", Data(other.entry.body.utf8)), ("tokens", other.entry.tokens ?? Data())]
        if let url = other.entry.audioFileURL { resources.append(("audio", try Data(contentsOf: url))) }
        for (kind, data) in resources {
            if kind == "audio" { try SyncEngine.awaitMissingAudio(in: manifest, from: peer, context: context) }
            let url = URL.temporaryDirectory.appending(path: UUID().uuidString)
            try data.write(to: url)
            SyncEngine.handleReceivedResource(
                name: "\(kind):\(entry.id.uuidString)", at: url, from: peer, context: context)
        }
    }

    func cleanUp() {
        try? FileManager.default.removeItem(at: audio)
        // Sync names installed audio after the entry.
        try? FileManager.default.removeItem(
            at: URL.documentsDirectory.appending(path: "\(entry.id.uuidString).m4a"))
    }
}
