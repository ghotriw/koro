import BookImport
import Foundation
import SwiftData

#if os(macOS)
    import AppKit
#else
    import UIKit
#endif

/// Merges a backup into the library as a part of one transaction, without suspending. A restore is the user's deliberate
/// act: unlike a sync it compares dates, and brings back what was deleted here. Fields with a date of their own merge by
/// it, whether or not their record is taken.
@MainActor
struct BackupMerge {
    private let archive: BackupArchive
    private let staging: BackupStaging
    private let context: ModelContext
    private let transaction: LibraryTransaction

    private var folders: [UUID: Folder]
    private var entries: [UUID: Entry]
    private let notes: [UUID: Note]
    private let tombstones: [UUID: Tombstone]
    /// Entries whose notes may not match their text: the text was replaced, or notes came.
    private var entriesToReanchor: Set<UUID> = []

    /// Reads all it needs of the library before it changes any of it.
    init(
        _ archive: BackupArchive, staging: BackupStaging, into context: ModelContext,
        within transaction: LibraryTransaction
    ) throws {
        self.archive = archive
        self.staging = staging
        self.context = context
        self.transaction = transaction
        folders = Dictionary(
            uniqueKeysWithValues: try context.fetch(FetchDescriptor<Folder>()).map { ($0.id, $0) })
        entries = Dictionary(uniqueKeysWithValues: try context.fetch(FetchDescriptor<Entry>()).map { ($0.id, $0) })
        notes = Dictionary(uniqueKeysWithValues: try context.fetch(FetchDescriptor<Note>()).map { ($0.id, $0) })
        tombstones = Dictionary(
            uniqueKeysWithValues: try context.fetch(FetchDescriptor<Tombstone>()).map { ($0.id, $0) })
    }

    mutating func run() throws {
        for item in archive.manifest.folders { try merge(item) }
        for item in archive.manifest.entries { try merge(item) }
        // The reading place of a book needs its chapter and the chapter's text.
        for item in archive.manifest.folders { folders[item.id]?.mergeReadingPlace(item.readingPlace) }
        for record in archive.manifest.notes { merge(record) }
        // Notes that came were made in the backup's text, which may differ from the one here; those here may point into a
        // text the backup replaced.
        NoteAnchoring.reanchorNotes(ofEntries: entriesToReanchor, in: context)
    }

    // MARK: - Versions

    /// A record that was not here keeps the backup's version, so that sync compares it with what was published
    /// before. Restoring what was deleted here is deliberate: its tombstone goes, and the version outranks it, so
    /// that it comes back on the other devices too.
    private func takeVersion(of saved: some LibraryRecord, as new: some Versionable) {
        new.version = saved.version
        new.observedVersion = saved.observedVersion
        guard let tombstone = tombstones[saved.id] else { return }
        context.delete(tombstone)
        new.version = max(saved.version, tombstone.version) + 1
    }

    /// A record here that took the backup's contents: a local change, which outranks both copies.
    private func outrank(_ saved: some LibraryRecord, in existing: some Versionable) {
        // Also a deletion made elsewhere that waits here, which `observedVersion` holds (`SyncEngine`).
        existing.version = max(existing.version, existing.observedVersion, saved.version, saved.observedVersion) + 1
        existing.observedVersion = existing.version
    }

    // MARK: - Folders

    private mutating func merge(_ item: BackupManifest.FolderItem) throws {
        let folder: Folder
        if let existing = folders[item.id] {
            folder = existing
            if item.updatedAt > existing.updatedAt {
                existing.name = item.name
                existing.updatedAt = item.updatedAt
                existing.sortOrder = item.sortOrder
                existing.iconName = item.iconName
                outrank(item, in: existing)
                existing.takeBookMetadata(of: item.record)
                try takeCover(of: item, for: existing)
            }
        } else {
            folder = Folder(
                id: item.id, name: item.name, createdAt: item.createdAt, updatedAt: item.updatedAt,
                sortOrder: item.sortOrder, iconName: item.iconName)
            folder.takeBookMetadata(of: item.record)
            try takeCover(of: item, for: folder)
            takeVersion(of: item, as: folder)
            context.insert(folder)
            folders[item.id] = folder
        }
        try takeBook(of: item, for: folder)
        folder.mergeContinuousPlayback(item.continuousPlayback, updatedAt: item.continuousPlaybackUpdatedAt)
        folder.mergeLastEntry(item.lastEntryID, updatedAt: item.lastEntryUpdatedAt)
        folder.mergeActivity(item.lastActivityAt)
        folder.mergeSpeechSettings(item.speechSettings)
    }

    private func takeCover(of item: BackupManifest.FolderItem, for folder: Folder) throws {
        // The backup was made before the cover came: a sync brings it, unless it is here.
        let awaited = item.awaitsCover ? item.coverHash : nil
        if let awaited, folder.coverHash == awaited {
            folder.awaitedCoverHash = nil
            return
        }
        folder.awaitedCoverHash = awaited
        if let old = CoverImageManager.shared.getURL(for: folder.coverImageName) { transaction.discards(old) }
        folder.coverImageName = nil
        folder.coverHash = nil
        guard let file = archive.cover(of: item), let image = PlatformImage(contentsOfFile: file.path),
            let name = CoverImageManager.shared.saveImage(image), let saved = CoverImageManager.shared.getURL(for: name)
        else { return }
        transaction.adds(saved)
        folder.coverImageName = name
        folder.coverHash = try FileHashing.sha256(url: saved)
    }

    /// The data of an imported book. A book that is here keeps its own.
    private func takeBook(of item: BackupManifest.FolderItem, for folder: Folder) throws {
        guard let payload = archive.books[item.id] else { return }
        // The device had no source file: the backup's is the one it keeps now.
        let source = staging.restoredSources.contains(item.id) ? BookImportService.sourceFileName : nil
        if let manifest = folder.bookManifest {
            if let source { manifest.sourceFileName = source }
            return
        }
        let manifest = try Folder.manifest(of: payload)
        manifest.sourceFileName = source
        context.insert(manifest)
        folder.bookManifest = manifest
        folder.bookDataHash = item.bookDataHash
    }

    // MARK: - Entries

    private mutating func merge(_ item: BackupManifest.EntryItem) throws {
        let contents = staging.takeContents(of: item.id)
        if let existing = entries[item.id] {
            // Not prepared when the entry here was newer. Its position still merges, by a date of its own.
            if let contents {
                try update(existing, from: item, contents)
            } else {
                mergePosition(of: item.record, recordIsNewer: false, restoredHash: nil, into: existing)
            }
        } else if let contents {
            try insert(item, contents)
        }
        // Without contents it was here when the files were prepared, and newer: a sync deleted it meanwhile.
        entries[item.id]?.mergeFinished(at: item.finishedAt, updatedAt: item.finishedUpdatedAt)
        entries[item.id]?.mergeAudioSource(item.audioSource, updatedAt: item.audioSourceUpdatedAt)
    }

    private mutating func insert(_ item: BackupManifest.EntryItem, _ contents: BackupStaging.Contents) throws {
        let entry = Entry(
            id: item.id, title: item.title, body: contents.body, createdAt: item.createdAt, updatedAt: item.updatedAt,
            sortOrder: item.sortOrder)
        let folder = item.folderId.flatMap { folders[$0] }
        try apply(contents, audio: contents.audio, of: item, to: entry, keepsRecording: false) { entry in
            takeVersion(of: item, as: entry)
            entry.deletedRecordings = item.deletedRecordings
            entry.folder = folder
            if let document = contents.document {
                entry.setDocument(document)
                entry.sourceRefs = item.folderId.flatMap { archive.books[$0]?.sourceRefs[item.id.uuidString] }
            }
            entry.takeContentFields(of: item.record)
            if entry.contentKind == .markdown { entry.recordBodyIdentity() }
            mergePosition(of: item.record, recordIsNewer: true, restoredHash: contents.audio?.hash, into: entry)
            context.insert(entry)
        }
        entries[item.id] = entry
    }

    private mutating func update(
        _ entry: Entry, from item: BackupManifest.EntryItem, _ contents: BackupStaging.Contents
    ) throws {
        // Imported content is immutable: a chapter with another document keeps its own, and its audio.
        let hasOtherDocument =
            contents.document != nil && entry.documentHash != nil && entry.documentHash != item.documentHash
        var keepsRecording = false
        var isBlocked = false
        switch AudioLibrary.fateOfRecording(
            of: entry,
            text: contents.document == nil ? MarkdownProjection.make(body: contents.body) : entry.projection,
            audioHash: contents.audio?.hash ?? item.audioHash,
            audioIsRecording: contents.audio != nil && item.audioOrigin?.generated == nil,
            deleted: item.deletedRecordings)
        {
        case .givesWay: break
        case .stays: keepsRecording = true
        case .blocks: isBlocked = true
        }
        // A sync made it newer while the files were prepared, it holds another document, or the backup's copy would cost
        // a recording that may be the only one.
        guard item.updatedAt > entry.updatedAt, !hasOtherDocument, !isBlocked else {
            mergePosition(of: item.record, recordIsNewer: false, restoredHash: nil, into: entry)
            return
        }
        let audio = keepsRecording ? nil : contents.audio
        let takesDocument = contents.document != nil && entry.documentHash == nil
        if entry.body != contents.body || takesDocument { entriesToReanchor.insert(entry.id) }
        let folder = item.folderId.flatMap { folders[$0] }
        try apply(contents, audio: audio, of: item, to: entry, keepsRecording: keepsRecording) { entry in
            entry.title = item.title
            entry.mergeDeletedRecordings(item.deletedRecordings)
            if let document = contents.document {
                if takesDocument { entry.setDocument(document) }
            } else {
                entry.replaceBody(contents.body)
            }
            entry.takeContentFields(of: item.record)
            entry.updatedAt = item.updatedAt
            outrank(item, in: entry)
            entry.folder = folder
            entry.sortOrder = item.sortOrder
            if let hash = audio?.hash { entry.position.dropSecondsThatCannotFollow(to: hash) }
            mergePosition(of: item.record, recordIsNewer: true, restoredHash: audio?.hash, into: entry)
        }
    }

    /// Runs `update` and gives the entry the backup's timings and audio.
    /// - Parameters:
    ///   - audio: the backup's audio, nil when it has none or a recording here stays.
    ///   - keepsRecording: the entry's recording stays, with the backup's text.
    private func apply(
        _ contents: BackupStaging.Contents, audio: BackupStaging.Contents.Audio?, of item: BackupManifest.EntryItem,
        to entry: Entry, keepsRecording: Bool, update: (Entry) -> Void
    ) throws {
        // Installed even when the stored hashes match: they don't prove what the local file holds.
        if let audio, let tokens = contents.tokens,
            let identity = TextIdentity(version: item.tokensProjectionVersion, hash: item.tokensTextHash)
        {
            let file = LibraryFiles.current.audio.appending(path: "\(UUID().uuidString).\(audio.url.pathExtension)")
            try AudioLibrary.install(
                audio.url, as: file, in: entry, tokens: tokens, timingsIdentity: identity,
                text: AudioLibrary.TimedText(identity: identity, length: .max), hash: audio.hash, within: transaction
            ) { entry in
                entry.audioOrigin = item.audioOrigin
                update(entry)
            }
            return
        }
        let previousTokens = entry.tokens
        // Audio the backup does not have here follows the backup's text as it follows an edit.
        if entry.audioHash != nil, entry.audioHash != item.audioHash {
            if entry.hasRecording, !keepsRecording {
                AudioLibrary.removeAudio(from: entry, within: transaction)
            } else if entry.contentKind == .markdown {
                try AudioLibrary.changeText(of: entry, to: contents.body, within: transaction)
            }
        }
        // The timings' identity comes only with the timings; kept timings keep their own.
        let keepsAudio = entry.audioHash != nil && entry.audioHash != item.audioHash
        if !keepsAudio, let tokens = contents.tokens {
            entry.setTimings(
                tokens, projectionVersion: item.tokensProjectionVersion, textHash: item.tokensTextHash,
                audioHash: item.tokensAudioHash)
        }
        update(entry)
        // The backup has no file for a chapter that had audio: its text and place stay, and the audio is missing here.
        if entry.audioHash == nil, let hash = item.audioHash {
            entry.audioHash = hash
            entry.fileSize = item.fileSize
            entry.audioOrigin = item.audioOrigin
            entry.localAudioState = .missing
        }
        if entry.audioHash == item.audioHash { entry.keepPlaceAsText(previousTimings: previousTokens) }
    }

    /// Applies the backup's position where it is newer than the local one, as sync does: by the position's own
    /// date, whether or not the entry itself is restored. The text offset applies to the same text. Seconds
    /// apply only to the audio they were measured in: `restoredHash` says the entry's audio comes from this
    /// backup; otherwise the backup's audio hash must match the local one. A position cleared here or there
    /// (a date without seconds) carries its date to an entry without a position.
    /// Seconds without a date count as of the entry's date, and only when the entry itself is newer than the local one.
    private func mergePosition(
        of record: EntryRecord, recordIsNewer: Bool, restoredHash: String?, into entry: Entry
    ) {
        var saved = ReadingPosition(
            textOffset: record.textOffset, textOffsetUpdatedAt: record.textOffsetUpdatedAt,
            textProjectionVersion: record.textOffsetProjectionVersion, textHash: record.textOffsetTextHash)
        // The offset applies to the text identity it was made in.
        let takesText = saved.fits(entry.textIdentity)
        let hasSameAudio = record.audioHash == entry.audioHash

        if restoredHash != nil || hasSameAudio {
            if let seconds = record.lastPosition {
                saved.seconds = seconds
                saved.secondsUpdatedAt = record.lastPositionUpdatedAt ?? (recordIsNewer ? record.updatedAt : nil)
                saved.audioHash = restoredHash ?? entry.audioHash
            } else if let savedDate = record.lastPositionUpdatedAt, entry.lastPosition == nil,
                savedDate > (entry.lastPositionUpdatedAt ?? .distantPast)
            {
                entry.lastPositionUpdatedAt = savedDate
            }
        }
        // The hash of the audio about to be installed, when the backup brings it.
        entry.position.merge(saved, takesText: takesText, audioHash: restoredHash ?? entry.audioHash)
        // Without audio from the backup, the entry's own audio and timings are in place to read the seconds.
        if restoredHash == nil, hasSameAudio { entry.keepPlaceAsText() }
    }

    // MARK: - Notes

    private mutating func merge(_ record: NoteRecord) {
        // Its entry is neither here nor in the backup.
        guard entries[record.entryId] != nil else { return }
        if let existing = notes[record.id] {
            guard record.updatedAt > existing.updatedAt else { return }
            existing.takeContents(of: record)
            existing.updatedAt = record.updatedAt
            outrank(record, in: existing)
        } else {
            let note = Note(record)
            takeVersion(of: record, as: note)
            context.insert(note)
        }
        entriesToReanchor.insert(record.entryId)
    }
}
