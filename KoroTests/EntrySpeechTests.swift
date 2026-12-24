import Foundation
import SwiftData
import Testing

@testable import Koro
@testable import KoroLibrary

/// Speech on the fly for entries outside books, spoken with the app's voice.
@MainActor
@Suite struct EntrySpeechTests {
    private func collection(_ entries: [TestChapter]) throws -> BookLibrary {
        try BookLibrary(chapters: entries, kind: .collection, speech: true)
    }

    @Test func playSpeaksAnEntryWithoutAudioInTheAppsVoice() async throws {
        let library = try collection([.silent])
        let session = library.session
        defer {
            session.shutDown()
            library.cleanUp()
        }
        let entry = library.entries[0]
        session.play(entry.id, fromTextOffset: 11)
        try await library.wait { session.state == .ready }
        #expect(session.liveSpeech?.settings.voice == "phonon:Teddy")
        #expect(session.liveSpeech?.offset == 11)
        // Saving the library does not interrupt the speech.
        let speech = session.liveSpeech
        try library.context.save()
        #expect(session.liveSpeech === speech)
        session.pause()
        #expect(entry.readingPlace == 11)
        #expect(entry.audioFileURL == nil)
        #expect(library.folder.readingPlace == nil)
        #expect(library.queue?.jobs().isEmpty == true)
    }

    @Test func anEntryWithoutAFolderIsSpoken() async throws {
        let library = try collection([])
        let session = library.session
        defer {
            session.shutDown()
            library.cleanUp()
        }
        let entry = Entry(title: "Loose", body: "alpha beta")
        library.context.insert(entry)
        try library.context.save()
        session.play(entry.id)
        try await library.wait { session.state == .ready }
        #expect(session.liveSpeech != nil)
    }

    @Test func choosingTheAppsVoiceRestartsAtTheSpokenWord() async throws {
        let library = try collection([.silent])
        let session = library.session
        defer {
            session.shutDown()
            library.cleanUp()
        }
        session.play(library.entries[0].id, fromTextOffset: 11)
        try await library.wait { session.state == .ready }
        BookSpeechSettings.select(voice: "af_bella", speed: 1.2, defaults: library.defaults)
        try await library.wait { session.liveSpeech?.settings.voice == "af_bella" }
        #expect(session.liveSpeech?.settings.speed == 1.2)
        #expect(session.liveSpeech?.offset == 11)
        #expect(session.playWhenReady)
    }

    @Test func theAppsVoiceDoesNotChangeABookBeingSpoken() async throws {
        let library = try BookLibrary(chapters: [.silent], speech: true)
        let session = library.session
        defer {
            session.shutDown()
            library.cleanUp()
        }
        session.play(library.entries[0].id)
        let speech = try #require(session.liveSpeech)
        BookSpeechSettings.select(voice: "bf_emma", speed: 1.2, defaults: library.defaults)
        try await Task.sleep(for: .milliseconds(100))
        #expect(session.liveSpeech === speech)
        #expect(speech.settings.voice == "af_heart")
    }

    @Test(arguments: [true, false])
    func editingTheTextKeepsTheSpokenWord(playing: Bool) async throws {
        let library = try collection([.silent])
        let session = library.session
        defer {
            session.shutDown()
            library.cleanUp()
        }
        let entry = library.entries[0]
        session.play(entry.id, fromTextOffset: 11)
        try await library.wait { session.state == .ready }
        if !playing { session.pause() }
        entry.replaceBody("🍏 **alpha** beta gamma delta")
        try library.context.save()
        let speech = try #require(session.liveSpeech)
        #expect(speech.text == "🍏 alpha beta gamma delta")
        #expect(speech.offset == 14)
        #expect(entry.readingPlace == 14)
        #expect(session.playWhenReady == playing)
    }

    /// A peer's edit and its newer place arrive in one save: the older local place must not win over it.
    @Test func aPlaceArrivingWithAnEditedTextIsTaken() async throws {
        let library = try collection([.silent])
        let session = library.session
        defer {
            session.shutDown()
            library.cleanUp()
        }
        let entry = library.entries[0]
        session.play(entry.id, fromTextOffset: 6)
        try await library.wait { session.state == .ready }
        session.pause()
        entry.replaceBody("alpha beta gamma delta epsilon")
        entry.recordReadingPlace(offset: 23)
        let arrived = entry.position
        try library.context.save()
        #expect(session.liveSpeech?.text == "alpha beta gamma delta epsilon")
        #expect(session.liveSpeech?.offset == 23)
        #expect(entry.position == arrived)
    }

    @Test func switchingTheEngineRestartsTheSpeechOnce() async throws {
        let library = try collection([.silent])
        let session = library.session
        defer {
            session.shutDown()
            library.cleanUp()
        }
        BookSpeechSettings.select(voice: "af_heart", speed: 1.5, defaults: library.defaults)
        let speak = session.synthesize
        var spoken: [String] = []
        session.synthesize = { text, start, settings, stream in
            spoken.append("\(settings.voice) \(settings.speed)")
            return try await speak(text, start, settings, stream)
        }
        session.play(library.entries[0].id)
        let first = try #require(session.liveSpeech)
        try await library.wait { session.state == .ready }
        BookSpeechSettings.select(voice: "phonon:Teddy", speed: 1, defaults: library.defaults)
        // Nothing restarts between the writes of one choice.
        #expect(session.liveSpeech === first)
        try await library.wait { session.liveSpeech !== first && session.state == .ready }
        #expect(spoken == ["af_heart 1.5", "phonon:Teddy 1.0"])
    }

    @Test func aWordTapKeepsSpeakingWhenAudioBecomesKnownElsewhere() async throws {
        let library = try collection([.silent])
        let session = library.session
        defer {
            session.shutDown()
            library.cleanUp()
        }
        let entry = library.entries[0]
        let model = PlaybackViewModel(entry: entry)
        model.bind(to: session)
        session.play(entry.id)
        try await library.wait { session.state == .ready }
        entry.audioHash = "elsewhere"
        try library.context.save()
        #expect(model.canSeek(to: NSRange(location: 11, length: 5)))
        model.seekToWord(at: NSRange(location: 11, length: 5))
        #expect(session.liveSpeech?.offset == 11)
        #expect(session.failureMessage == nil)
    }

    @Test func removingTheAudioOfAnEntryOnlyShownLeavesNoError() async throws {
        let library = try collection([.audio])
        let session = library.session
        defer {
            session.shutDown()
            library.cleanUp()
        }
        let entry = library.entries[0]
        session.prepare(entry.id)
        AudioLibrary.removeAudio(from: entry)
        #expect(session.state == .idle)
        session.play(entry.id)
        try await library.wait { session.state == .ready }
        #expect(session.liveSpeech != nil)
    }

    @Test(arguments: [
        // Inserted right before the spoken word, also when it shares the word's first letter.
        ("alpha new beta gamma", 10), ("alpha big beta gamma", 10), ("alpha 👩‍💻 beta gamma", 12),
        // Edits on both sides of it, after it, and of the word itself.
        ("one alpha beta delta", 10), ("alpha beta new gamma", 6), ("alpha delta gamma", 6),
        // The word became part of a longer one, also with another edit before it.
        ("alpha unbeta gamma", 6), ("alpha betas gamma", 6), ("alphabeta gamma", 0), ("one alpha unbeta gamma", 10),
        // The words before it are gone.
        ("beta gamma", 0),
    ])
    func theSpokenWordIsCarriedAcrossAnEdit(new: String, expected: Int) {
        #expect(LiveSpeech.offset(6, in: "alpha beta gamma", movedTo: new) == expected)
    }

    @Test(arguments: ["alpha new beta", "alpha beta gamma", "alpha beta.", "alpha beta 👩‍💻", "alpha"])
    func theEndOfTheTextStaysTheEndAcrossAnEdit(new: String) {
        #expect(LiveSpeech.offset(10, in: "alpha beta", movedTo: new) == new.utf16.count)
    }

    /// The two spellings of "é" are equal strings of different UTF-16 lengths.
    @Test func aChangeOfNormalizationRefreshesTheSpeech() async throws {
        let library = try collection([.silent])
        let session = library.session
        defer {
            session.shutDown()
            library.cleanUp()
        }
        let entry = library.entries[0]
        entry.replaceBody("**caf\u{E9}** beta gamma")
        try library.context.save()
        session.play(entry.id, fromTextOffset: 5)
        try await library.wait { session.state == .ready }
        entry.replaceBody("**cafe\u{301}** beta gamma")
        try library.context.save()
        let speech = try #require(session.liveSpeech)
        #expect(speech.length == 16)
        #expect(speech.offset == 6)
        #expect(entry.readingPlace == 6)
        try await library.wait { speech.activeRange == NSRange(location: 6, length: 4) }
    }

    /// The changed text shares half of the emoji with the old one: the place must not land inside a character.
    @Test func editingTheSpokenWordContinuesAtAWord() async throws {
        let library = try collection([.silent])
        let session = library.session
        defer {
            session.shutDown()
            library.cleanUp()
        }
        let entry = library.entries[0]
        entry.replaceBody("alpha 🍏beta gamma")
        try library.context.save()
        session.play(entry.id, fromTextOffset: 8)
        try await library.wait { session.state == .ready }
        entry.replaceBody("alpha 🍎delta gamma")
        try library.context.save()
        let speech = try #require(session.liveSpeech)
        #expect(speech.offset == speech.wordOffset(near: speech.offset))
        #expect(try SpeechStart.word(speech.offset).offset(in: speech.text) == 0)
        try await library.wait { session.state == .ready }
    }

    @Test func audioThatIsKnownButNotHereIsNotReplacedBySpeech() throws {
        let library = try collection([.silent])
        defer { library.cleanUp() }
        library.entries[0].audioHash = "elsewhere"
        library.session.play(library.entries[0].id)
        #expect(library.session.liveSpeech == nil)
        #expect(library.session.state == .failed(.missing))
    }

    @Test func continuousPlaybackStillPassesOverEntriesWithoutAudio() async throws {
        let library = try collection([.audio, .silent, .audio])
        let session = library.session
        defer {
            session.shutDown()
            library.cleanUp()
        }
        session.play(library.entries[0].id)
        try await library.settle()
        try await library.endCurrentItem()
        #expect(session.entryID == library.entries[2].id)
    }
}
