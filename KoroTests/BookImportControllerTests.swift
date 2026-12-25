import Foundation
import SwiftData
import Testing

@testable import Koro
@testable import KoroLibrary

@MainActor
struct BookImportControllerTests {
    private let storage = BookStorage(root: .temporaryDirectory.appending(path: "Books-\(UUID().uuidString)"))
    private let activity = LibraryActivity()
    private let controller = BookImportController()
    private let context: ModelContext

    init() throws {
        context = ModelContext(
            try ModelContainer(
                for: Schema(LibrarySchema.models), configurations: ModelConfiguration(isStoredInMemoryOnly: true)))
    }

    private func book(_ title: String) throws -> URL {
        var epub = TestEPUB.standard()
        epub.title = title
        return try epub.write()
    }

    private func finish() async { while !activity.isIdle { await Task.yield() } }

    private func names() throws -> [String] { try context.fetch(FetchDescriptor<Folder>()).map(\.name).sorted() }

    @Test func everyFileIsImportedAlsoAfterOneThatFailsAndThoseThatComeMeanwhile() async throws {
        let damaged = URL.temporaryDirectory.appending(path: "\(UUID().uuidString).epub")
        try Data("not a book".utf8).write(to: damaged)
        let files = [try book("One"), damaged, try book("Two")]
        let late = try book("Three")
        defer {
            for file in files + [late, storage.root] { try? FileManager.default.removeItem(at: file) }
        }

        controller.start(files, context: context, activity: activity, storage: storage)
        #expect(controller.place?.total == 3)
        controller.start([late], context: context, activity: activity, storage: storage)
        #expect(controller.place?.total == 4)
        await finish()

        #expect(try names() == ["One", "Three", "Two"])
        guard case .ended(let ended) = controller.state else {
            Issue.record("the import did not end: \(controller.state)")
            return
        }
        #expect(ended.map(\.fileName) == (files + [late]).map(\.lastPathComponent))
        #expect(ended.map { (try? $0.result.get())?.title } == ["One", nil, "Two", "Three"])
        // Files that were not opened from another app are the user's own.
        #expect(files.allSatisfy { FileManager.default.fileExists(atPath: $0.path) })
    }

    @Test func cancellingStopsTheFilesThatWaitToo() async throws {
        let files = [try book("One"), try book("Two")]
        defer {
            for file in files + [storage.root] { try? FileManager.default.removeItem(at: file) }
        }

        controller.start(files, context: context, activity: activity, storage: storage)
        controller.cancel()
        await finish()

        #expect(try names().isEmpty)
        guard case .idle = controller.state else {
            Issue.record("the import goes on: \(controller.state)")
            return
        }
    }

    @Test func aFileThatComesRightAfterCancelIsImported() async throws {
        let files = [try book("One"), try book("Two")]
        let late = try book("Three")
        defer {
            for file in files + [late, storage.root] { try? FileManager.default.removeItem(at: file) }
        }

        controller.start(files, context: context, activity: activity, storage: storage)
        controller.cancel()
        controller.start([late], context: context, activity: activity, storage: storage)
        await finish()

        #expect(try names() == ["Three"])
    }

    /// Erasing the library cancels its work: nothing may be imported afterwards.
    @Test func filesThatWaitAreNotImportedAfterTheLibraryIsErased() async throws {
        let files = [try book("One"), try book("Two")]
        defer {
            for file in files + [storage.root] { try? FileManager.default.removeItem(at: file) }
        }

        controller.start(files, context: context, activity: activity, storage: storage)
        await activity.cancelAllAndWait()

        #expect(try names().isEmpty)
        #expect(!controller.isRunning)
    }

    /// Whoever asks: the settings can be closed and opened again while a restore runs.
    @Test func onlyOneBackupIsRestoredAtATime() async throws {
        let source = ModelContext(
            try ModelContainer(
                for: Schema(LibrarySchema.models), configurations: ModelConfiguration(isStoredInMemoryOnly: true)))
        source.insert(Folder(name: "Restored"))
        try source.save()
        let backup = try await BackupManager.shared.createBackup(modelContext: source, books: storage)
        defer { ScratchFolder.remove(containing: backup) }
        let missing = URL.temporaryDirectory.appending(path: "\(UUID().uuidString).korobackup")
        let restore = BackupRestoreController()

        restore.start(backup, context: context, activity: activity, books: storage)
        restore.start(missing, context: context, activity: activity, books: storage)
        #expect(restore.isRunning)
        await finish()
        #expect(!restore.isRunning && restore.error == nil)
        #expect(try names() == ["Restored"])

        restore.start(missing, context: context, activity: activity, books: storage)
        await finish()
        #expect(!restore.isRunning && restore.error != nil)
    }

    @Test func everyOpenedBackupIsAskedAbout() {
        let files = ["a.korobackup", "b.epub", "c.KOROBACKUP"].map { URL.temporaryDirectory.appending(path: $0) }
        var backups = OpenedBackups()
        backups.add([files[0]])
        backups.askAboutNext()
        backups.add([files[1], files[2]])
        backups.askAboutNext()
        #expect(backups.asked == files[0])
        backups.answered()
        backups.askAboutNext()
        #expect(backups.asked == files[2])
        backups.answered()
        backups.askAboutNext()
        #expect(backups.asked == nil)
    }

    @Test func copiesOfAnEarlierRunAreDeletedAndTheOneJustOpenedStays() throws {
        let inbox = URL.temporaryDirectory.appending(path: "Inbox-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: inbox) }
        for name in ["old.epub", "opened.epub"] { try Data("a".utf8).write(to: inbox.appending(path: name)) }

        OpenedFile.discard(
            OpenedFile.copies(in: inbox), except: [inbox.appending(path: "opened.epub")], inbox: inbox)

        #expect(OpenedFile.copies(in: inbox).map(\.lastPathComponent) == ["opened.epub"])
    }

    @Test func onlyTheCopyInTheInboxIsDeleted() throws {
        let inbox = URL.temporaryDirectory.appending(path: "Inbox-\(UUID().uuidString)")
        let own = URL.temporaryDirectory.appending(path: "\(UUID().uuidString).epub")
        let copy = inbox.appending(path: "a.epub")
        try FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true)
        for file in [own, copy] { try Data("a".utf8).write(to: file) }
        defer { for file in [own, inbox] { try? FileManager.default.removeItem(at: file) } }

        for file in [own, copy] { OpenedFile.discard(file, inbox: inbox) }

        #expect(FileManager.default.fileExists(atPath: own.path))
        #expect(!FileManager.default.fileExists(atPath: copy.path))
    }
}

/// The app that hosts the tests must not open the developer's library.
@Test func theTestsHaveALibraryOfTheirOwn() {
    #expect(LibraryFiles.current.documents.path != URL.documentsDirectory.path)
    #expect(LibraryFiles.current.documents.path.contains("KoroScratch"))
}
