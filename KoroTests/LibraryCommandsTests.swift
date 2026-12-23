import Foundation
import SpeechAlignmentCore
import SwiftData
import Testing

@testable import Koro

/// The user's changes to folders and entries, on a store on disk that was opened anew: a rollback must cope with
/// objects nobody has loaded yet.
@MainActor
@Suite(.serialized) struct LibraryCommandsTests {
    private struct DiskFull: Error {}

    enum Command: CaseIterable {
        case deleteEntry, deleteFolder, editText, changeCover, removeCover, free, addSpokenEntry, addFolder,
            useBookVoice
    }

    @Test(arguments: Command.allCases)
    func aCommandThatCannotBeSavedLeavesTheRecordsAndTheFiles(command: Command) throws {
        let library = try Library()
        defer { library.cleanUp() }
        let before = try library.snapshot()
        let id = try library.entry().id
        let revision = AudioLibrary.revision(of: id)
        var saves = 0

        #expect(throws: DiskFull.self) {
            try library.run(command) {
                saves += 1
                if saves == 2 { throw DiskFull() }
                try $0.save()
            }
        }

        #expect(saves == 2)
        #expect(!library.context.hasChanges)
        // Work that reads the audio, such as hashing it, is still of use.
        #expect(AudioLibrary.revision(of: id) == revision)
        #expect(try library.snapshot() == before)
        // Nor does a later save finish it.
        try library.context.save()
        #expect(try library.snapshot() == before)
    }

    @Test(arguments: Command.allCases)
    func aCommandIsStoredWithItsFilesAtOnce(command: Command) throws {
        let library = try Library()
        defer { library.cleanUp() }
        let before = try library.snapshot()

        try library.run(command) { try $0.save() }

        let after = try library.snapshot()
        #expect(!library.context.hasChanges)
        func gone(_ name: String) -> Bool { before.files[name] != nil && after.files[name] == nil }
        switch command {
        case .deleteEntry:
            #expect(after.entries.isEmpty && after.notes == 0 && after.chosen.isEmpty)
            #expect(after.folders == before.folders && after.tombstones == ["entry"])
            #expect(gone(library.audioName) && gone(library.chosenName) && !gone(library.coverName))
        case .deleteFolder:
            #expect(after.entries.isEmpty && after.folders.isEmpty && after.notes == 0 && after.chosen.isEmpty)
            #expect(after.tombstones == ["entry", "folder"])
            #expect(gone(library.audioName) && gone(library.chosenName) && gone(library.coverName))
        case .editText:
            #expect(after.entries.map(\.body) == ["nothing alike"] && after.entries.map(\.audio) == [nil])
            #expect(gone(library.audioName))
        case .changeCover:
            #expect(after.folders.map(\.cover) == [library.newCoverName])
            #expect(after.folders.map(\.coverHash) == [FileHashing.sha256(string: "new cover")])
            #expect(gone(library.coverName) && !gone(library.newCoverName))
        case .removeCover:
            #expect(after.folders.map(\.cover) == [nil] && after.folders.map(\.coverHash) == [nil])
            #expect(gone(library.coverName))
        case .free:
            #expect(after.entries.map(\.audio) == [nil] && after.entries.map(\.hash) == before.entries.map(\.hash))
            #expect(gone(library.audioName))
        case .addSpokenEntry:
            let added = try #require(after.entries.first { $0.title == "Spoken" })
            #expect(after.entries.count == 2 && added.audio.map { after.files[$0] } == Data("speech".utf8))
            #expect(!FileManager.default.fileExists(atPath: library.speechDirectory.path))
        case .addFolder:
            #expect(after.folders.map(\.name) == ["Added", "Folder"])
            #expect(after.folders.first?.cover == library.newCoverName && after.folders.first?.coverHash != nil)
        case .useBookVoice:
            #expect(after.chosen.isEmpty && gone(library.chosenName) && !gone(library.audioName))
        }
    }

    /// What is pending may be another screen's edit.
    @Test func aCommandStopsWhenThePendingChangesCannotBeSaved() throws {
        let library = try Library()
        defer { library.cleanUp() }
        let entry = try library.entry()
        entry.title = "Pending"
        #expect(throws: DiskFull.self) {
            try DeletionService.delete(entry, in: library.context, save: { _ in throw DiskFull() })
        }
        #expect(entry.title == "Pending" && library.context.hasChanges && !entry.isDeleted)
        #expect(library.fileExists(library.audioName))
    }

    /// The alignment of a deleted entry can have just ended. Reading the text of a deleted model traps.
    @Test func theAlignmentOfAnEntryDeletedMeanwhileIsRefused() throws {
        let library = try Library()
        defer { library.cleanUp() }
        let entry = try library.entry()
        let audio = AlignmentBookCreationService.CurrentAudio(of: entry)
        try DeletionService.delete(entry, in: library.context)
        #expect(throws: AlignmentError.self) {
            try AlignmentBookCreationService.requireUnchanged(
                entry, markdown: "alpha beta", chapter: nil, audio: audio, in: library.context)
        }
    }

    @Test func anEntryIsNotAddedToAFolderDeletedMeanwhile() throws {
        let library = try Library()
        defer { library.cleanUp() }
        let folder = try library.folder()
        try DeletionService.delete(folder, in: library.context)
        #expect(throws: LibraryCommands.FolderDeleted.self) {
            try LibraryCommands.add(Entry(title: "New", body: "text"), to: folder, in: library.context)
        }
        #expect(try library.snapshot().entries.isEmpty && !library.context.hasChanges)
    }

    @Test func aCoverThatCannotBeReadIsAnErrorAndChangesNothing() throws {
        let library = try Library()
        defer { library.cleanUp() }
        let before = try library.snapshot()
        let folder = try library.folder()
        #expect(throws: LibraryCommands.CoverUnreadable.self) {
            try LibraryCommands.change(
                folder, to: .init(name: "Other", icon: "book.fill", cover: "missing.jpg", continuousPlayback: true),
                in: library.context)
        }
        #expect(try library.snapshot() == before)
    }

    @Test func anEditThatWouldCostTheRecordingAsksFirst() throws {
        let library = try Library(recording: true)
        defer { library.cleanUp() }
        let before = try library.snapshot()
        let entry = try library.entry()
        #expect(throws: AudioLibrary.RecordingWouldBeLost.self) {
            try LibraryCommands.edit(entry, title: "New", body: "nothing alike", in: library.context)
        }
        #expect(try library.snapshot() == before)
        try LibraryCommands.edit(
            entry, title: "New", body: "nothing alike", deletingRecording: true, in: library.context)
        #expect(entry.title == "New" && entry.audioHash == nil && entry.deletedRecordings.count == 1)
        #expect(!library.fileExists(library.audioName))
    }

    /// The player keeps its place and its state, and hears of no change.
    @Test(arguments: [Command.editText, .free])
    func aFailedChangeToTheHeldAudioLeavesThePlayerAlone(command: Command) throws {
        let library = try BookLibrary(chapters: [.audio])
        defer { library.cleanUp() }
        let session = library.session
        let entry = library.entries[0]
        entry.audioOrigin = SpeechInput.origin(
            textIdentity: entry.textIdentity, voice: "af_heart", speed: 1, modelVersion: "r")
        session.play(entry.id)
        session.pause()
        session.seek(to: 0.5)
        let item = try #require(session.currentItem)
        let state = session.state
        let move = session.pausedMove
        var saves = 0
        let save: (ModelContext) throws -> Void = {
            saves += 1
            if saves == 2 { throw DiskFull() }
            try $0.save()
        }

        #expect(throws: DiskFull.self) {
            if command == .free {
                _ = try BookAudioCommands.free(
                    [entry], in: library.context, queue: session.queue, session: session, save: save)
            } else {
                try LibraryCommands.edit(entry, title: nil, body: "another text", in: library.context, save: save)
            }
        }

        #expect(session.currentItem === item && session.state == state && session.pausedMove == move)
        #expect(abs(session.currentTime - 0.5) < 0.01)
        #expect(entry.body == "alpha beta gamma delta" && AudioLibrary.existingFile(for: entry) != nil)
    }

    // MARK: - Support

    private struct Snapshot: Equatable {
        struct EntryState: Equatable {
            var title: String
            var body: String
            var audio: String?
            var hash: String?
            var timings: Data?
            var version: Int64
        }
        struct FolderState: Equatable {
            var name: String
            var cover: String?
            var coverHash: String?
            var version: Int64
        }
        var entries: [EntryState]
        var folders: [FolderState]
        var notes: Int
        var tombstones: [String]
        var chosen: [UUID]
        /// The contents of the library's files, by name.
        var files: [String: Data]
    }

    /// A folder with a cover and one entry with audio, a note and a chosen file.
    private final class Library {
        let context: ModelContext
        let audioName = "\(UUID().uuidString).m4a"
        let coverName = "\(UUID().uuidString).jpg"
        let newCoverName = "\(UUID().uuidString).jpg"
        let chosenName: String
        let speechDirectory = URL.temporaryDirectory.appending(path: UUID().uuidString)
        private let container: ModelContainer
        private let store = URL.temporaryDirectory.appending(path: "commands-\(UUID().uuidString)")
        private let entryID: UUID
        private let queue = AudioQueue(work: SpeechWork())

        init(recording: Bool = false) throws {
            let fm = FileManager.default
            for directory in [store, .documentsDirectory.appending(path: "Covers"), ChosenAudioFile.directory] {
                try fm.createDirectory(at: directory, withIntermediateDirectories: true)
            }
            func open(_ store: URL) throws -> ModelContainer {
                try ModelContainer(
                    for: Schema(LibrarySchema.models),
                    configurations: ModelConfiguration(url: store.appending(path: "default.store")))
            }
            let making = ModelContext(try open(store))
            let folder = Folder(name: "Folder", coverImageName: coverName)
            folder.coverHash = FileHashing.sha256(string: "cover")
            making.insert(folder)
            let entry = Entry(title: "Entry", body: "alpha beta", folder: folder)
            entryID = entry.id
            making.insert(entry)
            entry.audioFileURL = .documentsDirectory.appending(path: audioName)
            try entry.timeAudio(hash: FileHashing.sha256(string: "audio"))
            entry.audioOrigin =
                recording
                ? .userFile(name: "a.mp3")
                : SpeechInput.origin(textIdentity: entry.textIdentity, voice: "af_heart", speed: 1, modelVersion: "r")
            making.insert(Note(entryId: entry.id, quote: "alpha", range: NSRange(location: 0, length: 5)))
            let chosen = ChosenAudioFile(entryID: entry.id, originalName: "a.mp3", fileExtension: "mp3")
            chosenName = chosen.copyURL().lastPathComponent
            making.insert(chosen)
            try making.save()

            container = try open(store)
            context = ModelContext(container)
            context.autosaveEnabled = false
            for (name, contents) in [
                (audioName, "audio"), (coverName, "cover"), (newCoverName, "new cover"), (chosenName, "chosen"),
            ] {
                try Data(contents.utf8).write(to: url(name))
            }
            queue.configure(context: context)
        }

        func entry() throws -> Entry { try #require(try context.fetch(FetchDescriptor<Entry>()).first) }
        func folder() throws -> Folder { try #require(try context.fetch(FetchDescriptor<Folder>()).first) }
        func fileExists(_ name: String) -> Bool { FileManager.default.fileExists(atPath: url(name).path) }

        private func url(_ name: String) -> URL {
            if name == chosenName { return ChosenAudioFile.directory.appending(path: name) }
            let isCover = name.hasSuffix(".jpg")
            return .documentsDirectory.appending(path: isCover ? "Covers/\(name)" : name)
        }

        func run(_ command: Command, save: (ModelContext) throws -> Void) throws {
            let folder = try folder()
            func properties(cover: String?) -> LibraryCommands.FolderProperties {
                .init(name: "Renamed", icon: "book.fill", cover: cover, continuousPlayback: false)
            }
            switch command {
            case .deleteEntry: try DeletionService.delete(try entry(), in: context, save: save)
            case .deleteFolder: try DeletionService.delete(folder, in: context, save: save)
            case .editText:
                try LibraryCommands.edit(try entry(), title: "New", body: "nothing alike", in: context, save: save)
            case .changeCover:
                try LibraryCommands.change(folder, to: properties(cover: newCoverName), in: context, save: save)
            case .removeCover:
                try LibraryCommands.change(folder, to: properties(cover: nil), in: context, save: save)
            case .free: _ = try BookAudioCommands.free([try entry()], in: context, queue: queue, save: save)
            case .addSpokenEntry:
                let new = Entry(title: "Spoken", body: "alpha beta")
                try FileManager.default.createDirectory(at: speechDirectory, withIntermediateDirectories: true)
                let audio = speechDirectory.appending(path: "speech.m4a")
                try Data("speech".utf8).write(to: audio)
                let speech = TTSService.StagedSpeech(
                    entryID: new.id, directory: speechDirectory, audioURL: audio, tokens: try new.evenTimings(),
                    audioHash: FileHashing.sha256(string: "speech"), textIdentity: new.textIdentity,
                    voice: "af_heart", speed: 1, modelVersion: "r")
                try LibraryCommands.add(new, to: folder, speech: speech, in: context, save: save)
            case .addFolder:
                var added = properties(cover: newCoverName)
                added.name = "Added"
                try LibraryCommands.addFolder(added, in: context, save: save)
            case .useBookVoice: try queue.useBookVoice(for: try entry(), save: save)
            }
        }

        /// What is on disk, read anew.
        func snapshot() throws -> Snapshot {
            let stored = ModelContext(container)
            let entries = try stored.fetch(FetchDescriptor<Entry>(sortBy: [SortDescriptor(\.title)]))
            var files: [String: Data] = [:]
            let names =
                [audioName, coverName, newCoverName, chosenName]
                + (try FileManager.default.contentsOfDirectory(atPath: URL.documentsDirectory.path))
                .filter { name in entries.contains { name.contains($0.id.uuidString) } }
            for name in names { files[name] = try? Data(contentsOf: url(name)) }
            return Snapshot(
                entries: entries.map {
                    .init(
                        title: $0.title, body: $0.body, audio: $0.audioFileURL?.lastPathComponent, hash: $0.audioHash,
                        timings: $0.tokens, version: $0.version)
                },
                folders: try stored.fetch(FetchDescriptor<Folder>(sortBy: [SortDescriptor(\.name)])).map {
                    .init(name: $0.name, cover: $0.coverImageName, coverHash: $0.coverHash, version: $0.version)
                },
                notes: try stored.fetchCount(FetchDescriptor<Note>()),
                tombstones: try stored.fetch(FetchDescriptor<Tombstone>()).map(\.entityType).sorted(),
                chosen: try stored.fetch(FetchDescriptor<ChosenAudioFile>()).map(\.fileID), files: files)
        }

        func cleanUp() {
            let names = [audioName, coverName, newCoverName, chosenName]
            let entries = (try? context.fetch(FetchDescriptor<Entry>())) ?? []
            let audio = entries.compactMap { $0.audioFileURL.map(AudioLibrary.file(of:)) }
            for file in names.map(url) + audio + [store, speechDirectory] {
                try? FileManager.default.removeItem(at: file)
            }
        }
    }
}
