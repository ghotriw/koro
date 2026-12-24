import AVFoundation
import BookImport
import KoroLibrary

/// The one chapter made ready ahead of the end of the one that plays, so that a book goes on without a gap. It owns
/// what it prepares and cancels it, until `take` hands it to the session. The session says which chapter comes next,
/// with which audio; what was prepared for another answer is never handed over.
final class NextChapterPreparation {
    /// A chapter and the audio it would play now. Any change of either makes another target.
    struct Target: Equatable {
        enum Source: Equatable {
            case file(URL, revision: Int)
            case speech(BookSpeechSettings, TextIdentity, offset: Int)
        }
        let id: UUID
        let source: Source
    }

    /// What is ready to play; empty when nothing fits.
    struct Ready {
        var file: AVPlayer?
        var speech: LiveSpeech?
    }

    /// How long before the end of the chapter the next one is prepared, in seconds of listening.
    static let window: TimeInterval = 30

    private(set) var speech: LiveSpeech?
    private(set) var file: AVPlayer?
    /// What comes next was looked up for this approach to the end, also when that was nothing or it failed.
    private var isChecked = false
    private var target: Target?

    private let work: SpeechWork
    /// Told of a failure of speech that was handed over: it is the session's by then.
    var handedOverFailed: (LiveSpeech, Error) -> Void = { _, _ in }

    init(work: SpeechWork) {
        self.work = work
    }

    /// The chapter that plays ends in `remaining` seconds of listening.
    /// - Returns: whether speech began to be prepared, which needs the engine.
    func approach(
        remaining: TimeInterval, wanted: () -> Target?,
        makeSpeech: (_ id: UUID, _ offset: Int, _ settings: BookSpeechSettings) -> LiveSpeech?
    ) -> Bool {
        // A rewind or rate change can take the listener out of the preparation window.
        if remaining > Self.window {
            if isChecked { discard() }
            return false
        }
        guard !isChecked else { return false }
        isChecked = true
        guard let target = wanted() else { return false }
        self.target = target
        switch target.source {
        case .file(let url, _):
            file = AVPlayer(url: url)
            return false
        case .speech(let settings, _, let offset):
            guard let speech = makeSpeech(target.id, offset, settings) else { return false }
            self.speech = speech
            speech.prepare(work: work) { [weak self, weak speech] error in
                guard let self, let speech else { return }
                if self.speech === speech {
                    // A speculative failure must not interrupt the current chapter.
                    speech.stop()
                    self.speech = nil
                } else {
                    handedOverFailed(speech, error)
                }
            }
            return true
        }
    }

    /// Hands over what is ready for `id`, if the session would still choose the same; it is the caller's from then on.
    func take(_ id: UUID, wanted: () -> Target?) -> Ready {
        guard let target, target.id == id, target == wanted() else { return Ready() }
        let taken = Ready(file: file?.currentItem?.status == .failed ? nil : file, speech: speech)
        speech = nil
        discard()
        return taken
    }

    /// Something in the library changed.
    func validate(wanted: () -> Target?) {
        if isChecked, target != wanted() { discard() }
    }

    func discard() {
        speech?.stop()
        speech = nil
        file = nil
        target = nil
        isChecked = false
    }
}
