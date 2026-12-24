import Foundation
import SwiftData

/// The user's changes to folders, entries and notes. Each is stored whole or not at all (`LibraryTransaction`), so a screen only
/// calls it and shows its error. Deletions are in `DeletionService`.
public enum LibraryCommands {
    struct CoverUnreadable: LocalizedError {
        var errorDescription: String? { "The cover image could not be read." }
    }

    struct FolderDeleted: LocalizedError {
        var errorDescription: String? { "The folder was deleted meanwhile." }
    }

    /// What the user sets in a folder's properties.
    public struct FolderProperties {
        public var name: String
        public var icon: String
        /// The name of the cover's file, already among the covers. If the command fails it is still the caller's.
        public var cover: String?
        public var continuousPlayback: Bool

        public init(name: String, icon: String, cover: String? = nil, continuousPlayback: Bool) {
            self.name = name
            self.icon = icon
            self.cover = cover
            self.continuousPlayback = continuousPlayback
        }
    }

    // MARK: - Folders

    @discardableResult
    public static func addFolder(
        _ properties: FolderProperties, in context: ModelContext,
        save: (ModelContext) throws -> Void = { try $0.save() }
    ) throws -> Folder {
        try LibraryTransaction.run(in: context, save: save) { _ in
            let last = try context.fetch(FetchDescriptor<Folder>()).map(\.sortOrder).max() ?? -1
            let folder = Folder(name: properties.name, sortOrder: last + 1, iconName: properties.icon)
            context.insert(folder)
            if let cover = properties.cover {
                folder.coverHash = try hash(ofCover: cover)
                folder.coverImageName = cover
            }
            folder.applyContinuousPlaybackChoice(properties.continuousPlayback)
            return folder
        }
    }

    public static func change(
        _ folder: Folder, to properties: FolderProperties, in context: ModelContext,
        save: (ModelContext) throws -> Void = { try $0.save() }
    ) throws {
        try LibraryTransaction.run(in: context, save: save) { transaction in
            folder.name = properties.name
            folder.iconName = properties.icon
            folder.applyContinuousPlaybackChoice(properties.continuousPlayback)
            if properties.cover != folder.coverImageName {
                let hash = try properties.cover.map(hash(ofCover:))
                if let old = CoverImageManager.shared.getURL(for: folder.coverImageName) { transaction.discards(old) }
                folder.coverImageName = properties.cover
                folder.coverHash = hash
                // The user's own choice replaces a cover that is still on its way.
                folder.awaitedCoverHash = nil
            }
            folder.markAsUpdated()
        }
    }

    /// Stores the order of the library's folders.
    public static func order(
        _ folders: [Folder], in context: ModelContext, save: (ModelContext) throws -> Void = { try $0.save() }
    ) throws {
        try LibraryTransaction.run(in: context, save: save) { _ in
            for (index, folder) in folders.enumerated() {
                folder.sortOrder = index
                folder.markAsUpdated()
            }
        }
    }

    /// Sets the voice and speed the book's audio is made with. Audio made with others becomes outdated.
    public static func setSpeech(
        voice: String, speed: Double, of folder: Folder, in context: ModelContext,
        save: (ModelContext) throws -> Void = { try $0.save() }
    ) throws {
        try LibraryTransaction.run(in: context, save: save) { _ in
            folder.setSpeechSettings(voice: voice, speed: speed)
        }
    }

    /// Without its hash, a cover would never reach the other devices.
    private static func hash(ofCover name: String) throws -> String {
        guard let file = CoverImageManager.shared.getURL(for: name) else { throw CoverUnreadable() }
        return try FileHashing.sha256(url: file)
    }

    // MARK: - Entries

    /// A sync can delete the folder while the audio of its new entry is made.
    public static func requireInLibrary(_ folder: Folder) throws {
        guard folder.modelContext != nil, !folder.isDeleted else { throw FolderDeleted() }
    }

    /// Adds `entry`, which is in no library yet, at the end of `folder`, with the speech made for it.
    /// - Parameter speech: removed by the caller if this fails.
    public static func add(
        _ entry: Entry, to folder: Folder, speech: StagedSpeech? = nil, in context: ModelContext,
        save: (ModelContext) throws -> Void = { try $0.save() }
    ) throws {
        try requireInLibrary(folder)
        try LibraryTransaction.run(in: context, save: save) { transaction in
            entry.recordBodyIdentity()
            entry.sortOrder = (folder.entries.map(\.sortOrder).max() ?? -1) + 1
            context.insert(entry)
            entry.folder = folder
            if let speech { try speech.install(in: entry, within: transaction) }
        }
    }

    /// Changes an entry's title or text; nil leaves it as it is. The audio follows the text (`AudioLibrary.changeText`).
    /// - Parameter deletingRecording: without the user's consent an edit that would cost a recording throws
    ///   `AudioLibrary.RecordingWouldBeLost`.
    public static func edit(
        _ entry: Entry, title: String?, body: String?, deletingRecording: Bool = false, in context: ModelContext,
        save: (ModelContext) throws -> Void = { try $0.save() }
    ) throws {
        guard title != nil || body != nil else { return }
        try LibraryTransaction.run(in: context, changingAudioOf: body == nil ? [] : [entry.id], save: save) {
            if let body {
                try AudioLibrary.changeText(of: entry, to: body, deletingRecording: deletingRecording, within: $0)
                NoteAnchoring.reanchorNotes(of: entry, in: context)
            }
            if let title { entry.title = title }
            entry.markAsUpdated()
        }
    }

    /// Stores the order of a folder's entries.
    public static func order(
        _ entries: [Entry], in context: ModelContext, save: (ModelContext) throws -> Void = { try $0.save() }
    ) throws {
        try LibraryTransaction.run(in: context, save: save) { _ in
            for (index, entry) in entries.enumerated() {
                entry.sortOrder = index
                entry.markAsUpdated()
            }
        }
    }

    public static func markUnfinished(
        _ entry: Entry, in context: ModelContext, save: (ModelContext) throws -> Void = { try $0.save() }
    ) throws {
        try LibraryTransaction.run(in: context, save: save) { _ in entry.markUnfinished() }
    }

    // MARK: - Notes

    /// - Parameter identity: the text `range` was chosen in, the one on screen.
    public static func addNote(
        quote: String, range: NSRange, in identity: TextIdentity, to entryID: UUID, in context: ModelContext,
        save: (ModelContext) throws -> Void = { try $0.save() }
    ) throws {
        try LibraryTransaction.run(in: context, save: save) { _ in
            let note = Note(entryId: entryID, quote: quote, range: range)
            note.projectionVersion = identity.version
            note.renderedTextHash = identity.hash
            note.markAsUpdated()
            context.insert(note)
        }
    }

    public static func setComment(
        _ comment: String, of note: Note, in context: ModelContext,
        save: (ModelContext) throws -> Void = { try $0.save() }
    ) throws {
        guard comment != note.comment else { return }
        try LibraryTransaction.run(in: context, save: save) { _ in
            note.comment = comment
            note.markAsUpdated()
        }
    }
}
