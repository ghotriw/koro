import Foundation

/// What Play does on a chapter of a book (docs/books-speech.md, decision 7). The first row that applies, top to
/// bottom; moving on to the next chapter in continuous playback uses the same rows.
nonisolated enum PlayDecision: Equatable, Sendable {
    /// The chapter's audio file is here, current or outdated: it plays, whatever its job is doing. A failed
    /// regeneration never stops listening.
    case play
    /// No playable audio and its job is queued or running: the job is raised to *listen*, and the session waits
    /// with its progress.
    case waitForJob
    /// Its job is blocked: waits and shows the reason, with the model's download.
    case blocked(String)
    /// Its job failed: waits and shows the error, with Retry.
    case failed(String)
    /// The audio is not on this device and comes with the next sync (decision 19).
    case missing(AudioOffer)
    /// The audio was freed here: waits and offers to fetch it, or the offer of the row above.
    case freed(AudioOffer)
    /// No audio, source *book*: generation is queued as *listen*.
    case generate
    /// No audio, source *user file*, a file chosen here: its alignment is queued as *listen*.
    case align
    /// No audio, source *user file*, no file chosen here: waits and offers "Choose File…".
    case chooseFile

    /// What the waiting session offers when audio is missing or freed here.
    enum AudioOffer: Equatable, Sendable {
        /// Align with the chosen file.
        case align
        /// Generate with the book's voice; offered only for a source *book*.
        case generate
        case nothing
    }

    /// Whether the decision queues a job itself.
    var queuesJob: Bool { self == .generate || self == .align }

    static func decide(
        fileHere: Bool, audioHash: String?, localState: LocalAudioState, source: AudioSource,
        chosenFileHere: Bool, job: (state: AudioJobState, message: String?)?
    ) -> PlayDecision {
        if fileHere { return .play }
        if let job {
            switch job.state {
            case .queued, .running: return .waitForJob
            case .blocked: return .blocked(job.message ?? "A model is not installed")
            case .failed: return .failed(job.message ?? "The audio could not be made")
            }
        }
        let offer: AudioOffer =
            source == .userFile ? (chosenFileHere ? .align : .nothing) : .generate
        if audioHash != nil {
            return localState == .evicted ? .freed(offer) : .missing(offer)
        }
        switch source {
        case .book: return .generate
        case .userFile: return chosenFileHere ? .align : .chooseFile
        }
    }
}

/// What the session that waits at a chapter tells the user, and what it offers.
nonisolated struct WaitingStatus: Equatable, Sendable {
    var decision: PlayDecision
    /// The running job's progress, 0 to 1, when it runs.
    var fraction: Double?
    /// Whether the job generates or aligns.
    var aligning = false

    /// One line for the mini-player, Now Playing and the reader.
    var text: String {
        switch decision {
        case .play: return ""
        case .waitForJob:
            guard let fraction else { return "Waiting for other audio" }
            return "\(aligning ? "Aligning" : "Generating") · \(Int((fraction * 100).rounded())) %"
        case .blocked(let reason): return reason
        case .failed(let message): return "Failed: \(message)"
        case .generate, .align: return "This chapter has no audio yet."
        case .missing: return "The audio is not on this device. It comes with the next sync."
        case .freed: return "The audio was freed on this device."
        case .chooseFile: return "Choose an audio file for this chapter."
        }
    }

    /// What the user can do from here.
    var actions: [Action] {
        switch decision {
        case .failed: return [.retry]
        // No job: it was cancelled, or has not been queued yet. The user decides.
        case .generate: return [.generate]
        case .align: return [.align]
        case .missing(let offer), .freed(let offer):
            // Freed audio can be fetched from a device that has it; missing audio is on its way already.
            var actions: [Action] = []
            if case .freed = decision { actions.append(.fetch) }
            switch offer {
            case .align: actions.append(.align)
            case .generate: actions.append(.generate)
            case .nothing: break
            }
            return actions
        default: return []
        }
    }

    enum Action: Equatable, Sendable {
        case retry, align, generate
        /// Freed audio: asks for it back, to come with the next sync with a device that has it.
        case fetch
    }
}
