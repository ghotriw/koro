import Foundation
import KoroLibrary

/// A local file wins. Only user files wait for alignment.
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
    case stream
    /// No audio, source *user file*, a file chosen here: its alignment is queued as *listen*.
    case align
    /// No audio, source *user file*, no file chosen here: waits and offers "Choose File…".
    case chooseFile

    /// What the waiting session offers when audio is missing or freed here.
    enum AudioOffer: Equatable, Sendable {
        /// Align with the chosen file.
        case align
        case nothing
    }

    static func decide(
        fileHere: Bool, audioHash: String?, localState: LocalAudioState, source: AudioSource,
        chosenFileHere: Bool, job: (state: AudioJobState, message: String?)?
    ) -> PlayDecision {
        if fileHere { return .play }
        if source == .book { return .stream }
        if let job {
            switch job.state {
            case .queued, .running: return .waitForJob
            case .blocked: return .blocked(job.message ?? "A model is not installed")
            case .failed: return .failed(job.message ?? "The audio could not be made")
            }
        }
        let offer: AudioOffer = chosenFileHere ? .align : .nothing
        if audioHash != nil {
            return localState == .evicted ? .freed(offer) : .missing(offer)
        }
        return chosenFileHere ? .align : .chooseFile
    }
}

/// What the session that waits at a chapter tells the user, and what it offers.
nonisolated struct WaitingStatus: Equatable, Sendable {
    var decision: PlayDecision
    /// The running job's progress, 0 to 1, when it runs.
    var fraction: Double?
    /// Whether the job generates or aligns.
    var aligning = false
    /// Why a sync does not bring audio that is missing here; nil when it does.
    var syncObstacle: String?

    /// One line for the mini-player, Now Playing and the reader.
    var text: String {
        switch decision {
        case .play: return ""
        case .waitForJob:
            guard let fraction else { return "Waiting for other audio" }
            return "\(aligning ? "Aligning" : "Generating") · \(Int((fraction * 100).rounded())) %"
        case .blocked(let reason): return reason
        case .failed(let message): return "Failed: \(message)"
        case .stream: return "Press Play to listen."
        case .align: return "This chapter has no audio yet."
        case .missing: return "The audio is not on this device. \(syncObstacle ?? "It comes with the next sync.")"
        case .freed: return "The audio was freed on this device." + (syncObstacle.map { " \($0)" } ?? "")
        case .chooseFile: return "Choose an audio file for this chapter."
        }
    }

    /// What the user can do from here.
    var actions: [Action] {
        switch decision {
        case .failed: return [.retry]
        // No job: it was cancelled, or has not been queued yet. The user decides.
        case .align: return [.align]
        case .missing(let offer), .freed(let offer):
            // Freed audio can be fetched from a device that has it; missing audio is on its way already.
            var actions: [Action] = []
            if case .freed = decision, syncObstacle == nil { actions.append(.fetch) }
            switch offer {
            case .align: actions.append(.align)
            case .nothing: break
            }
            return actions
        default: return []
        }
    }

    enum Action: Equatable, Sendable {
        case retry, align
        /// Freed audio: asks for it back, to come with the next sync with a device that has it.
        case fetch
    }
}
