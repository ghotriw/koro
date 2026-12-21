import BookImport
import Foundation
import SwiftData
import Testing

@testable import Koro

#if os(macOS)
    import AppKit
#elseif os(iOS)
    import UIKit
#endif

/// Markdown that exercises the offsets: surrogate pairs, combining marks, right-to-left text, emoji sequences and
/// nested or unusual formatting.
private nonisolated let markdownFixtures = [
    "",
    "plain text",
    "**bold** and *italic* and ***both***",
    "**bold *nested* more**",
    "📖 **мир**",
    "𝄞 **clef** 😀 *smile*",
    "e\u{301} *e\u{301}* **a\u{308}**",
    "**مرحبا** بالعالم\nשלום *עולם*",
    "👨‍👩‍👧 *family* 🇺🇦 **flag**",
    "line one\n\nline *two*\n  indented",
    "\\*escaped\\* and `code` and [link](https://example.com)",
    "**unclosed and [broken",
    "   leading and trailing   ",
    "~~struck~~ ^super^ _under_",
]

@Suite struct MarkdownProjectionTests {
    @Test(arguments: markdownFixtures)
    func projectionTextEqualsCleanText(markdown: String) {
        let projection = MarkdownProjection.make(body: markdown)
        #expect(projection.text.utf16.elementsEqual(MarkdownTextHelper.cleanText(from: markdown).utf16))
    }

    @Test(arguments: markdownFixtures)
    func rangesFollowTheTextWithoutGaps(markdown: String) {
        let projection = MarkdownProjection.make(body: markdown)
        let length = projection.text.utf16.count
        var next = 0
        for inline in projection.inlines {
            #expect(inline.range.location == next)
            next = inline.range.upperBound
        }
        #expect(next == (projection.inlines.isEmpty ? 0 : length))
        // A paragraph spans a non-empty text; none for empty text.
        #expect(projection.blocks.map(\.range) == (length == 0 ? [] : [UTF16Range(location: 0, length: length)]))
    }

    @Test func formattingBecomesMarksOnInlineRanges() {
        let projection = MarkdownProjection.make(body: "a **b *c* d** *e*")
        let marked = projection.inlines.map { inline -> String in
            let text = (projection.text as NSString).substring(with: inline.range.nsRange)
            return "\(text):\(inline.marks.map(\.rawValue).sorted().joined(separator: "+"))"
        }
        #expect(marked == ["a :", "b :strong", "c:emphasis+strong", " d:strong", " :", "e:emphasis"])
    }

    @Test func theHashIsOfTheRenderedTextNotTheMarkdown() {
        let plain = MarkdownProjection.make(body: "one two")
        let formatted = MarkdownProjection.make(body: "one **two**")
        #expect(plain.textHash == formatted.textHash)
        #expect(plain != formatted)
        #expect(plain.textHash != MarkdownProjection.make(body: "one three").textHash)
    }

    @Test(arguments: markdownFixtures)
    func theReadersAttributedStringEqualsTheProjection(markdown: String) {
        let projection = MarkdownProjection.make(body: markdown)
        let rendered = MarkdownTextHelper.attributedString(
            from: projection, fontSize: 18, fontDesign: .standard, lineSpacing: 1.5, textOpacity: 1)
        #expect(rendered.string.utf16.elementsEqual(projection.text.utf16))
        let fromMarkdown = MarkdownTextHelper.attributedString(
            from: markdown, fontSize: 18, fontDesign: .standard, lineSpacing: 1.5, textOpacity: 1)
        // The same styling through both entry points. Colors are dynamic and never compare equal.
        #expect(fromMarkdown.string == rendered.string)
        var index = 0
        while index < rendered.length {
            var range = NSRange(location: 0, length: 0)
            let font = rendered.attribute(.font, at: index, effectiveRange: &range)
            #expect(
                (fromMarkdown.attribute(.font, at: index, effectiveRange: nil) as AnyObject?)?.isEqual(font) == true)
            index = NSMaxRange(range)
        }
    }

    #if os(macOS)
        @Test @MainActor
        func theTranscriptStorageEqualsTheProjection() {
            for markdown in markdownFixtures {
                let projection = MarkdownProjection.make(body: markdown)
                let view = TranscriptTextView(
                    projection: projection, activeRange: nil, fontSize: 18, lineSpacing: 1.5, fontDesign: .standard,
                    textOpacity: 1, highlightColor: .yellow, onWordTapped: { _ in })
                let storage = NSTextStorage()
                view.render(in: storage, coordinator: TranscriptTextView.Renderer(view)) { _, _ in }
                #expect(storage.string.utf16.elementsEqual(projection.text.utf16))
            }
        }
    #endif
}

@Suite struct ProjectionCacheTests {
    private func key(_ hash: String, kind: EntryContentKind = .markdown, version: Int = 1) -> ProjectionCache.Key {
        .init(kind: kind, scope: .main, contentHash: hash, version: version)
    }

    @Test func aSecondRequestForTheSameKeyIsAHit() {
        let cache = ProjectionCache()
        var builds = 0
        for _ in 0..<3 {
            _ = cache.projection(for: key("a")) {
                builds += 1
                return .plain("a")
            }
        }
        #expect(builds == 1)
        #expect(cache.hits == 2)
        #expect(cache.misses == 1)
    }

    @Test func eachPartOfTheKeyMakesItsOwnEntry() {
        let cache = ProjectionCache()
        let keys = [
            key("a"), key("b"), key("a", kind: .document), key("a", version: 2),
            ProjectionCache.Key(kind: .markdown, scope: .note("n1"), contentHash: "a", version: 1),
        ]
        for key in keys { _ = cache.projection(for: key) { .plain("x") } }
        #expect(cache.misses == keys.count)
        #expect(cache.count == keys.count)
    }

    @Test func theLeastRecentlyUsedProjectionIsDroppedAtTheBound() {
        let cache = ProjectionCache(limit: 2)
        _ = cache.projection(for: key("a")) { .plain("a") }
        _ = cache.projection(for: key("b")) { .plain("b") }
        // Using `a` again makes `b` the oldest.
        _ = cache.projection(for: key("a")) { .plain("a") }
        _ = cache.projection(for: key("c")) { .plain("c") }
        #expect(cache.count == 2)
        let before = cache.misses
        _ = cache.projection(for: key("a")) { .plain("a") }
        #expect(cache.misses == before)
        _ = cache.projection(for: key("b")) { .plain("b") }
        #expect(cache.misses == before + 1)
    }

    @Test func anEntryProjectsOncePerBody() {
        let entry = Entry(title: "E", body: "cached **body** \(UUID().uuidString)")
        let before = ProjectionCache.shared.misses
        let first = entry.projection
        let second = entry.projection
        #expect(first == second)
        #expect(ProjectionCache.shared.misses == before + 1)
        entry.body += " more"
        _ = entry.projection
        #expect(ProjectionCache.shared.misses == before + 2)
    }
}

// MARK: - Text identity

private func library() throws -> ModelContext {
    ModelContext(
        try ModelContainer(
            for: Schema(LibrarySchema.models), configurations: ModelConfiguration(isStoredInMemoryOnly: true)))
}

private func words(_ entries: [(String, Int, Int, Double)]) throws -> Data {
    try JSONEncoder().encode(
        entries.map {
            WordToken(
                word: $0.0, nsRange: NSRange(location: $0.1, length: $0.2), startTime: $0.3, endTime: $0.3 + 0.5)
        })
}

@Suite struct TextIdentityTests {
    @Test func theEntryNamesItsIdentityWhereItSetsTheBody() {
        let entry = Entry(title: "E", body: "one **two**")
        entry.recordBodyIdentity()
        #expect(entry.projectionVersion == TextProjection.version)
        #expect(entry.renderedTextHash == MarkdownProjection.make(body: "one two").textHash)
        #expect(entry.renderedTextLength == 7)
        #expect(entry.bodyHash == FileHashing.sha256(string: "one **two**"))
    }

    @Test func aFormattingChangeKeepsThePositionAndTheTimings() throws {
        let entry = Entry(title: "E", body: "one two three")
        entry.recordBodyIdentity()
        entry.audioHash = "A"
        entry.setTimings(try words([("one", 0, 3, 0), ("two", 4, 3, 1)]), for: entry.projection)
        entry.position.readTo(4, at: Date(timeIntervalSince1970: 10), identity: entry.textIdentity)

        entry.replaceBody("one **two** *three*")

        #expect(entry.textOffset == 4)
        #expect(entry.readingPlace == 4)
        #expect(entry.timingsAreCurrent)
        #expect(entry.words.count == 2)
    }

    @Test func aDifferentTextClearsThePositionAndStalesTheTimings() throws {
        let entry = Entry(title: "E", body: "one two three")
        entry.recordBodyIdentity()
        entry.audioHash = "A"
        entry.setTimings(try words([("one", 0, 3, 0), ("two", 4, 3, 1)]), for: entry.projection)
        entry.position.readTo(4, at: Date(timeIntervalSince1970: 10), identity: entry.textIdentity)

        entry.replaceBody("one two four")

        #expect(entry.textOffset == nil)
        #expect(entry.readingPlace == nil)
        #expect(!entry.timingsAreCurrent)
        #expect(entry.words.isEmpty)
        // They are still stored: the same text brings them back to use.
        #expect(entry.tokens != nil)
        entry.replaceBody("one two three")
        #expect(entry.words.count == 2)
    }

    @Test func timingsOfAnotherIdentityCountAsAbsent() throws {
        let entry = Entry(title: "E", body: "one two")
        entry.recordBodyIdentity()
        entry.audioHash = "A"
        let data = try words([("one", 0, 3, 0)])
        entry.setTimings(
            data, projectionVersion: TextProjection.version, textHash: "another text", audioHash: "A")
        #expect(entry.words.isEmpty)
        entry.setTimings(
            data, projectionVersion: TextProjection.version + 1, textHash: entry.renderedTextHash, audioHash: "A")
        #expect(entry.words.isEmpty)
        entry.setTimings(data, projectionVersion: nil, textHash: nil, audioHash: "A")
        #expect(entry.words.isEmpty)
        entry.setTimings(data, for: entry.projection)
        #expect(entry.words.count == 1)
    }

    @Test func staleTimingsNeitherPlaceNorConvertAPosition() throws {
        let entry = Entry(title: "E", body: "one two three")
        entry.recordBodyIdentity()
        entry.audioHash = "A"
        entry.setTimings(
            try words([("one", 0, 3, 0), ("two", 4, 3, 1), ("three", 8, 5, 2)]),
            projectionVersion: 1, textHash: "another text")

        // Without current timings listening gives seconds only.
        entry.recordPosition(seconds: 1.2, duration: nil, at: Date(timeIntervalSince1970: 5))
        #expect(entry.lastPosition == 1.2)
        #expect(entry.textOffset == nil)

        // A text position cannot give seconds either.
        entry.lastPosition = nil
        entry.lastPositionUpdatedAt = nil
        entry.position.readTo(8, at: Date(timeIntervalSince1970: 9), identity: entry.textIdentity)
        #expect(entry.startTime() == nil)

        entry.setTimings(entry.tokens, for: entry.projection)
        #expect(entry.startTime() == 2)
    }

    @Test func aPositionOfAnotherIdentityIsNotTaken() {
        let entry = Entry(title: "E", body: "one two three")
        entry.recordBodyIdentity()
        var peer = ReadingPosition(
            textOffset: 4, textOffsetUpdatedAt: Date(timeIntervalSince1970: 50), textProjectionVersion: 1,
            textHash: "another text")
        #expect(!peer.fits(entry.textIdentity))
        entry.position.merge(peer, takesText: peer.fits(entry.textIdentity), audioHash: nil)
        #expect(entry.textOffset == nil)

        peer.nameTextIdentity(entry.textIdentity)
        entry.position.merge(peer, takesText: peer.fits(entry.textIdentity), audioHash: nil)
        #expect(entry.textOffset == 4)
        #expect(entry.textOffsetTextHash == entry.textIdentity.hash)
    }

    @Test func anOffsetWithoutAnIdentityFitsNothing() {
        let entry = Entry(title: "E", body: "one two")
        entry.recordBodyIdentity()
        let unnamed = ReadingPosition(textOffset: 3, textOffsetUpdatedAt: .now)
        #expect(!unnamed.fits(entry.textIdentity))
        #expect(!unnamed.fits(nil))
    }

    // MARK: Notes

    @Test @MainActor
    func aNoteOfAnotherIdentityIsReanchoredByItsQuote() throws {
        let context = try library()
        let entry = Entry(title: "E", body: "intro here. target there")
        entry.recordBodyIdentity()
        let note = Note(entryId: entry.id, quote: "target", range: NSRange(location: 0, length: 6))
        note.projectionVersion = 1
        note.renderedTextHash = "older text"
        context.insert(entry)
        context.insert(note)

        NoteAnchoring.reanchorNotes(of: entry, in: context)

        #expect(note.range == NSRange(location: 12, length: 6))
        #expect(note.textIdentity == entry.textIdentity)
        #expect(note.range(in: entry.textIdentity) == NSRange(location: 12, length: 6))
    }

    @Test @MainActor
    func aNoteWithoutAMatchStaysUnresolvedAndKeepsItsQuote() throws {
        let context = try library()
        let entry = Entry(title: "E", body: "intro here. target there")
        entry.recordBodyIdentity()
        let note = Note(entryId: entry.id, quote: "target", comment: "mine", range: NSRange(location: 12, length: 6))
        note.projectionVersion = entry.textIdentity.version
        note.renderedTextHash = entry.textIdentity.hash
        context.insert(entry)
        context.insert(note)

        entry.replaceBody("something else entirely")
        NoteAnchoring.reanchorNotes(of: entry, in: context)

        #expect(note.range == nil)
        #expect(note.quote == "target")
        #expect(note.comment == "mine")
        #expect(note.range(in: entry.textIdentity) == nil)
    }

    @Test @MainActor
    func aFormattingChangeLeavesNotesAlone() throws {
        let context = try library()
        let entry = Entry(title: "E", body: "intro here. target there")
        entry.recordBodyIdentity()
        let note = Note(entryId: entry.id, quote: "target", range: NSRange(location: 12, length: 6))
        note.projectionVersion = entry.textIdentity.version
        note.renderedTextHash = entry.textIdentity.hash
        context.insert(entry)
        context.insert(note)
        let version = note.version

        entry.replaceBody("intro here. **target** there")
        NoteAnchoring.reanchorNotes(of: entry, in: context)

        #expect(note.version == version)
        #expect(note.range(in: entry.textIdentity) == NSRange(location: 12, length: 6))
    }

    // MARK: Audio identity of timings

    @Test func timingsOfAnotherAudioCountAsAbsent() throws {
        let entry = Entry(title: "E", body: "one two")
        entry.recordBodyIdentity()
        entry.audioHash = "A"
        entry.setTimings(try words([("one", 0, 3, 0)]), for: entry.projection)
        #expect(entry.tokensAudioHash == "A")
        #expect(entry.words.count == 1)

        // New audio arrives with the old timings still there.
        entry.audioHash = "B"
        #expect(!entry.timingsAreCurrent)
        #expect(entry.words.isEmpty)
        // The audio comes back, and so do they.
        entry.audioHash = "A"
        #expect(entry.words.count == 1)
    }

    @Test func timingsWithoutAnAudioIdentityAreStale() throws {
        let entry = Entry(title: "E", body: "one two")
        entry.recordBodyIdentity()
        entry.audioHash = "A"
        entry.setTimings(
            try words([("one", 0, 3, 0)]), projectionVersion: TextProjection.version, textHash: entry.renderedTextHash)
        #expect(entry.tokensAudioHash == nil)
        #expect(!entry.timingsAreCurrent)
    }

    @Test func timingsWrittenBeforeTheAudioIsHashedWaitForItsHash() throws {
        let entry = Entry(title: "E", body: "one two")
        entry.recordBodyIdentity()
        entry.audioFileURL = URL(fileURLWithPath: "/tmp/audio.m4a")
        entry.setTimings(try words([("one", 0, 3, 0)]), for: entry.projection)
        #expect(entry.tokensAudioHash == Entry.pendingTimingsAudio)
        #expect(!entry.timingsAreCurrent)

        // The hash of that very audio arrives (`FileHashing.backfillHashes`).
        entry.audioHash = "A"
        entry.tokensAudioHash = Entry.pendingTimingsAudio == entry.tokensAudioHash ? "A" : entry.tokensAudioHash
        #expect(entry.timingsAreCurrent)
    }

    @Test func aPendingMarkNeverEqualsAHashOfAnotherAudio() throws {
        let entry = Entry(title: "E", body: "one two")
        entry.recordBodyIdentity()
        entry.audioFileURL = URL(fileURLWithPath: "/tmp/audio.m4a")
        entry.setTimings(try words([("one", 0, 3, 0)]), for: entry.projection)
        entry.audioHash = "B"  // other audio arrived before the hash was filled in
        #expect(!entry.timingsAreCurrent)
    }

    @Test func installingTimingsNamesThemForThatAudio() throws {
        let entry = Entry(title: "E", body: "one two")
        entry.recordBodyIdentity()
        let staged = URL.temporaryDirectory.appending(path: "\(UUID().uuidString).m4a")
        try Data("a".utf8).write(to: staged)
        let destination = URL.temporaryDirectory.appending(path: "\(UUID().uuidString).m4a")
        defer { try? FileManager.default.removeItem(at: destination) }
        try AudioLibrary.install(
            staged, as: destination, in: entry, tokens: try words([("one", 0, 3, 0)]),
            timingsIdentity: entry.projection.identity, hash: "H"
        ) { _ in }
        #expect(entry.tokensAudioHash == "H")
        #expect(entry.timingsAreCurrent)

        // Other audio with the same timings kept: they are for the old audio.
        let next = URL.temporaryDirectory.appending(path: "\(UUID().uuidString).m4a")
        try Data("b".utf8).write(to: next)
        try AudioLibrary.install(next, as: destination, in: entry, tokens: entry.tokens, hash: "H2") { _ in }
        #expect(entry.audioHash == "H2")
        #expect(!entry.timingsAreCurrent)
    }

    // MARK: Note duplicates

    @Test @MainActor
    func aRepeatedQuoteIsNotGuessed() throws {
        let context = try library()
        let entry = Entry(title: "E", body: "the cat sat. the cat ran.")
        entry.recordBodyIdentity()
        let note = Note(entryId: entry.id, quote: "the cat", comment: "keep", range: NSRange(location: 0, length: 7))
        note.projectionVersion = 1
        note.renderedTextHash = "older text"
        context.insert(entry)
        context.insert(note)

        // The old place now holds other text, and the quote occurs twice.
        entry.replaceBody("a dog sat. the cat ran. the cat sat.")
        NoteAnchoring.reanchorNotes(of: entry, in: context)

        #expect(note.range == nil)
        #expect(note.quote == "the cat")
        #expect(note.comment == "keep")
    }

    @Test @MainActor
    func aRepeatedQuoteStillAtItsPlaceStays() throws {
        let context = try library()
        let entry = Entry(title: "E", body: "the cat sat. the cat ran.")
        entry.recordBodyIdentity()
        let note = Note(entryId: entry.id, quote: "the cat", range: NSRange(location: 13, length: 7))
        note.projectionVersion = 1
        note.renderedTextHash = "older text"
        context.insert(entry)
        context.insert(note)

        NoteAnchoring.reanchorNotes(of: entry, in: context)

        #expect(note.range == NSRange(location: 13, length: 7))
        #expect(note.textIdentity == entry.textIdentity)
    }

    @Test @MainActor
    func aSingleOccurrenceIsBoundWhereverItMoved() throws {
        let context = try library()
        let entry = Entry(title: "E", body: "one. the cat ran.")
        entry.recordBodyIdentity()
        let note = Note(entryId: entry.id, quote: "the cat", range: NSRange(location: 0, length: 7))
        note.projectionVersion = 1
        note.renderedTextHash = "older text"
        context.insert(entry)
        context.insert(note)

        NoteAnchoring.reanchorNotes(of: entry, in: context)

        #expect(note.range == NSRange(location: 5, length: 7))
    }

    // MARK: Review fixes

    @Test func theStoreFormatIsRaisedSoOldStoresAreRecreatedAfterConfirmation() {
        #expect(FormatVersions.store == 2)
        #expect(
            StoreLaunchPlan.plan(storeExists: true, recordedFormat: 1, currentFormat: FormatVersions.store)
                == .askBeforeRecreating)
    }

    @Test func aTextEditCarriesOnlyCurrentTimings() throws {
        let current = Entry(title: "E", body: "one two three")
        current.recordBodyIdentity()
        current.audioHash = "A"
        current.setTimings(try words([("one", 0, 3, 0), ("three", 8, 5, 2)]), for: current.projection)
        current.carryTimings(toEditedBody: "one two three four")
        current.replaceBody("one two three four")
        #expect(current.timingsAreCurrent)

        // Timings made for other audio stay as they are, stale, and are not renamed to this text.
        let stale = Entry(title: "E", body: "one two three")
        stale.recordBodyIdentity()
        stale.audioHash = "A"
        stale.setTimings(try words([("one", 0, 3, 0)]), for: stale.projection)
        stale.audioHash = "B"
        let before = stale.tokens
        let identity = (stale.tokensProjectionVersion, stale.tokensTextHash, stale.tokensAudioHash)
        stale.carryTimings(toEditedBody: "one two three four")
        stale.replaceBody("one two three four")
        #expect(stale.tokens == before)
        #expect(stale.tokensTextHash == identity.1)
        #expect(stale.tokensAudioHash == identity.2)
        #expect(!stale.timingsAreCurrent)
    }

    @Test func theEntrysIdentityIsAlwaysTheCurrentTexts() {
        let entry = Entry(title: "E", body: "one two")
        entry.recordBodyIdentity()
        // A stored identity that fell behind the body is not believed.
        entry.body = "one two three"
        #expect(entry.textIdentity == MarkdownProjection.make(body: "one two three").identity)
        entry.recordBodyIdentity()
        #expect(entry.renderedTextHash == entry.textIdentity.hash)
        entry.position.readTo(3, at: .now, identity: entry.textIdentity)
        #expect(entry.readingPlace == 3)
    }

    @Test func aPendingAudioMarkIsNeverSent() throws {
        let entry = Entry(title: "E", body: "one two")
        entry.recordBodyIdentity()
        entry.audioFileURL = URL(fileURLWithPath: "/tmp/audio.m4a")
        entry.setTimings(try words([("one", 0, 3, 0)]), for: entry.projection)
        #expect(entry.tokensAudioHash == Entry.pendingTimingsAudio)

        let context = try library()
        context.insert(entry)
        try context.save()
        let manifest = try #require(SyncManifest.build(from: context))
        #expect(try #require(manifest.entries.first).tokensAudioHash == nil)
    }

    // MARK: Note edits

    @Test @MainActor
    func anInsertionBeforeANoteWithACommonQuoteKeepsItsAnchor() throws {
        let context = try library()
        let entry = Entry(title: "E", body: "the end of the road and the sea")
        entry.recordBodyIdentity()
        // The second "the".
        let note = Note(entryId: entry.id, quote: "the", range: NSRange(location: 11, length: 3))
        note.projectionVersion = entry.textIdentity.version
        note.renderedTextHash = entry.textIdentity.hash
        context.insert(entry)
        context.insert(note)

        entry.replaceBody("so the end of the road and the sea")
        NoteAnchoring.reanchorNotes(of: entry, in: context)

        #expect(note.range == NSRange(location: 14, length: 3))
        #expect(note.textIdentity == entry.textIdentity)
    }

    @Test @MainActor
    func anEditThatTouchesTheNoteFallsBackToTheOnlyOccurrenceOrNothing() throws {
        let context = try library()
        let entry = Entry(title: "E", body: "aaa target bbb")
        entry.recordBodyIdentity()
        let note = Note(entryId: entry.id, quote: "target", range: NSRange(location: 4, length: 6))
        note.projectionVersion = entry.textIdentity.version
        note.renderedTextHash = entry.textIdentity.hash
        context.insert(entry)
        context.insert(note)

        entry.replaceBody("aaa tar target get bbb")  // the middle of the old note changed; one quote remains
        NoteAnchoring.reanchorNotes(of: entry, in: context)
        #expect(note.range == NSRange(location: 8, length: 6))

        let repeated = Note(entryId: entry.id, quote: "tar", range: NSRange(location: 4, length: 3))
        repeated.projectionVersion = entry.textIdentity.version
        repeated.renderedTextHash = entry.textIdentity.hash
        context.insert(repeated)
        entry.replaceBody("aaa tar target tar bbb")
        NoteAnchoring.reanchorNotes(of: entry, in: context)
        #expect(repeated.range == NSRange(location: 4, length: 3))  // carried across the edit that followed it
    }

    @Test func aTextEditMapsRangesAroundTheChange() {
        let edit = TextEdit(
            from: TextIdentity(version: 1, hash: "h"), old: "one two three", new: "one 2 three")
        #expect(edit.map(NSRange(location: 0, length: 3)) == NSRange(location: 0, length: 3))
        #expect(edit.map(NSRange(location: 8, length: 5)) == NSRange(location: 6, length: 5))
        #expect(edit.map(NSRange(location: 4, length: 3)) == nil)
    }

    #if os(macOS)
        @Test @MainActor
        func theReadingLineFindsTheNearestCharacterOnEmptyLines() throws {
            let view = TranscriptTextView.TranscriptView(usingTextLayoutManager: true)
            view.frame = CGRect(x: 0, y: 0, width: 400, height: 300)
            let text = "first\n\n\nlast"
            try #require(view.textStorage).setAttributedString(
                MarkdownTextHelper.attributedString(
                    from: text, fontSize: 18, fontDesign: .standard, lineSpacing: 1.5, textOpacity: 1))
            let manager = try #require(view.textLayoutManager)
            manager.ensureLayout(for: manager.documentRange)
            let origin = view.textContainerOrigin
            let length = (text as NSString).length
            var seen: [Int] = []
            for y in stride(from: 1.0, to: 120.0, by: 10.0) {
                let offset = try #require(view.nearestOffset(to: NSPoint(x: origin.x + 2, y: origin.y + y)))
                #expect(offset >= 0 && offset <= length)
                seen.append(offset)
            }
            // Moving down never moves back, and every line, empty ones too, answers.
            #expect(seen == seen.sorted())
            #expect(seen.first == 0)
            #expect(seen.contains { $0 > 5 })
        }
    #endif

    // MARK: Reading without audio

    @Test func theReadingPlaceIsSavedWithTheIdentityAndRestoredOnlyInThatText() {
        let entry = Entry(title: "E", body: "one two three")
        entry.recordBodyIdentity()
        #expect(entry.readingPlace == nil)

        entry.recordReadingPlace(offset: 8, at: Date(timeIntervalSince1970: 20))
        #expect(entry.textOffset == 8)
        #expect(entry.textOffsetUpdatedAt == Date(timeIntervalSince1970: 20))
        #expect(entry.textOffsetTextHash == entry.textIdentity.hash)
        #expect(entry.readingPlace == 8)

        // Beyond the text it is the end.
        entry.recordReadingPlace(offset: 500)
        #expect(entry.readingPlace == 13)

        entry.replaceBody("another text")
        #expect(entry.readingPlace == nil)
    }

    // MARK: Backup

    @Test @MainActor
    func aRestoredOffsetOfAnotherIdentityIsNotApplied() async throws {
        let source = try library()
        let entry = Entry(title: "E", body: "text")
        entry.recordBodyIdentity()
        entry.textOffset = 2
        entry.textOffsetUpdatedAt = Date(timeIntervalSince1970: 800)
        entry.textOffsetProjectionVersion = 1
        entry.textOffsetTextHash = "another text"
        source.insert(entry)
        try source.save()
        let archive = try await BackupManager.shared.createBackup(modelContext: source)
        defer { try? FileManager.default.removeItem(at: archive) }

        let restored = try library()
        try await BackupManager.shared.restoreBackup(from: archive, modelContext: restored)

        let result = try #require(try restored.fetch(FetchDescriptor<Entry>()).first)
        #expect(result.textOffset == nil)
        #expect(result.renderedTextHash == entry.renderedTextHash)
    }

    @Test @MainActor
    func restoredTimingsOfAnotherIdentityCountAsAbsent() async throws {
        let source = try library()
        let entry = Entry(title: "E", body: "one two")
        entry.recordBodyIdentity()
        entry.setTimings(try words([("one", 0, 3, 0)]), projectionVersion: 1, textHash: "another text")
        source.insert(entry)
        try source.save()
        let archive = try await BackupManager.shared.createBackup(modelContext: source)
        defer { try? FileManager.default.removeItem(at: archive) }

        let restored = try library()
        try await BackupManager.shared.restoreBackup(from: archive, modelContext: restored)

        let result = try #require(try restored.fetch(FetchDescriptor<Entry>()).first)
        #expect(result.words.isEmpty)
        #expect(result.tokens != nil)
    }
}
