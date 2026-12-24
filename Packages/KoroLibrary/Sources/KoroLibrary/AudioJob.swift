import Foundation
import SwiftData

// Phase 4a, step 3 (docs/books-speech.md, decisions 1, 3, 8 and 14): the local queue of a book's chapters that
// are to be generated or aligned.

/// What a job is for. Recorded when it is queued and checked again every time it is about to start.
public nonisolated enum AudioJobIntent: String, Codable, Sendable {
    /// The chapter has no audio.
    case create
    /// The chapter's audio is outdated, named by the `audioHash` the user saw.
    case replace
    /// The user's "Generate Again": whatever the audio is.
    case regenerate
    /// The chapter's chosen file, named by its file id.
    case align

    public var isGeneration: Bool { self != .align }
}

public nonisolated enum AudioJobState: String, Codable, Sendable {
    case queued, running
    /// Waits for a model this device lacks; `message` says which.
    case blocked
    /// Failed; `message` says why. Retried only by the user.
    case failed
}

/// A chapter's job in the local queue. Never synced or backed up, so it needs no format change. One job per
/// chapter at most. On launch a running job becomes queued: work is never resumed in the middle.
@Model
public nonisolated final class AudioJob {
    @Attribute(.unique) public var entryID: UUID
    /// Tells this job from an earlier one of the same chapter, such as one that was cancelled while its work was
    /// still unwinding.
    public var token = UUID()
    /// The book, so that deleting it can remove its jobs.
    public var folderID: UUID?
    public var intent: AudioJobIntent
    public var priority: SpeechPriority
    public var state: AudioJobState = AudioJobState.queued
    /// The error or the reason the job is blocked.
    public var message: String?
    /// Raised by choosing a file, changing the source, cancelling or queueing the job again, so that a result made
    /// for an earlier revision is discarded.
    public var revision: Int = 0
    /// The chapter's `audioHash` when the job was queued; nil is a value too: the chapter had no audio.
    var recordedAudioHash: String?
    /// For alignment: the id of the chosen file the job was queued with.
    public var chosenFileID: UUID?
    /// The chapter's place in the book, for the order within one priority.
    public var chapterOrder: Int
    public var createdAt: Date

    public init(
        entry: Entry, intent: AudioJobIntent, priority: SpeechPriority,
        chosenFileID: UUID? = nil, createdAt: Date = .now
    ) {
        entryID = entry.id
        folderID = entry.folder?.id
        self.intent = intent
        self.priority = priority
        recordedAudioHash = entry.audioHash
        self.chosenFileID = chosenFileID
        chapterOrder = entry.sortOrder
        self.createdAt = createdAt
    }

    /// Whether the job is still needed, checked every time it is about to start (decision 8): the chapter's
    /// `audioHash` is still the recorded one, and what the intent also requires. A job that is not needed is
    /// removed, not failed: audio that arrived by sync or a restore, or a change of source, is never replaced by a
    /// job queued before it.
    public func isStillNeeded(
        entry: Entry?, settings: BookSpeechSettings?, chosen: ChosenAudioFile?,
        modelVersion: (SpeechEngineKind) -> String
    ) -> Bool {
        guard let entry, entry.audioHash == recordedAudioHash else { return false }
        switch intent {
        case .create:
            return entry.audioSource == .book && recordedAudioHash == nil
        case .replace:
            return entry.audioSource == .book
                && entry.hasOutdatedAudio(settings: settings, modelVersion: modelVersion)
        case .regenerate:
            return entry.audioSource == .book
        case .align:
            return entry.audioSource == .userFile && chosen != nil && chosen?.fileID == chosenFileID
        }
    }
}

/// What a job saw of its chapter when it started. The result is saved only if all of it is unchanged (decision 14).
public nonisolated struct AudioJobBasis: Equatable, Sendable {
    public var textIdentity: TextIdentity
    public var audio: AudioLibrary.CurrentAudio?
    public var source: AudioSource
    var sourceDate: Date?
    public var revision: Int
    public var chosenFileID: UUID?

    @MainActor
    public init(entry: Entry, job: AudioJob) {
        textIdentity = entry.textIdentity
        audio = AudioLibrary.CurrentAudio(of: entry)
        source = entry.audioSource
        sourceDate = entry.audioSourceUpdatedAt
        revision = job.revision
        chosenFileID = job.chosenFileID
    }
}
