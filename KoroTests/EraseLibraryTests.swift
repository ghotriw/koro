import Foundation
import SwiftData
import Testing

@testable import Koro

/// Everything here lives under a temporary directory: erasing deletes files, so no test may touch the real ones.
private struct Sandbox {
    let root = URL.temporaryDirectory.appending(path: "erase-\(UUID().uuidString)")
    var documents: URL { root.appending(path: "Documents") }
    var support: URL { root.appending(path: "Support") }
    var books: URL { support.appending(path: "Books") }
    var models: URL { support.appending(path: "Koro/Models") }
    var storeURL: URL { support.appending(path: "default.store") }

    init() throws {
        let fm = FileManager.default
        let staging = books.appending(path: "Staging/\(UUID().uuidString)")
        let book = books.appending(path: UUID().uuidString)
        for directory in [
            documents.appending(path: "Covers"), staging, book, models.appending(path: "kokoro"),
        ] {
            try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        let id = UUID().uuidString
        let files = [
            documents.appending(path: "\(id).m4a"), documents.appending(path: "\(id).unknownext"),
            documents.appending(path: "tts-\(id)-abcd1234.m4a"), documents.appending(path: "Covers/c.jpg"),
            staging.appending(path: "part.epub"), book.appending(path: "resource.png"),
            models.appending(path: "kokoro/model.bin"),
        ]
        for file in files { try Data("x".utf8).write(to: file) }
    }

    var store: LibraryStore {
        LibraryStore(url: storeURL, format: 1, files: LibraryFiles(documents: documents, books: books))
    }

    func remove() {
        // A failure test leaves a directory read-only.
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: support.path)
        try? FileManager.default.removeItem(at: root)
    }

    func contents(of directory: URL) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []).sorted()
    }
}

private struct Failure: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

@MainActor
@Test func erasingTheLibraryEmptiesEveryLibraryDirectoryAndOpensAFreshStore() async throws {
    let sandbox = try Sandbox()
    defer { sandbox.remove() }
    let defaultsKey = "erase-test-\(UUID().uuidString)"
    UserDefaults.standard.set("grid", forKey: defaultsKey)
    defer { UserDefaults.standard.removeObject(forKey: defaultsKey) }
    let launcher = LibraryLauncher(store: sandbox.store, publishesNowPlaying: false)
    guard case .ready(let old, _) = launcher.state else { throw Failure("the library did not open") }
    old.mainContext.insert(Folder(name: "Old"))
    try old.mainContext.save()

    await launcher.erase()?.value

    guard case .ready(let fresh, _) = launcher.state else {
        throw Failure("the new library did not open: \(launcher.state)")
    }
    #expect(try fresh.mainContext.fetch(FetchDescriptor<Folder>()).isEmpty)
    #expect(sandbox.contents(of: sandbox.documents).isEmpty)
    #expect(!FileManager.default.fileExists(atPath: sandbox.books.path))
    #expect(sandbox.store.recordedFormat == 1)
    #expect(sandbox.store.plan == .open)
    // Models and settings stay.
    #expect(FileManager.default.fileExists(atPath: sandbox.models.appending(path: "kokoro/model.bin").path))
    #expect(UserDefaults.standard.string(forKey: defaultsKey) == "grid")
}

@MainActor
@Test func erasingTheLibraryLeavesFilesTheLibraryDoesNotOwn() async throws {
    let sandbox = try Sandbox()
    defer { sandbox.remove() }
    try Data("keep".utf8).write(to: sandbox.documents.appending(path: "notes.txt"))
    let launcher = LibraryLauncher(store: sandbox.store, publishesNowPlaying: false)

    await launcher.erase()?.value

    #expect(sandbox.contents(of: sandbox.documents) == ["notes.txt"])
}

@MainActor
@Test func erasingTheLibraryCancelsAndWaitsForRunningWork() async throws {
    let sandbox = try Sandbox()
    defer { sandbox.remove() }
    let launcher = LibraryLauncher(store: sandbox.store, publishesNowPlaying: false)
    var cancelled = false
    var finished = false
    LibraryActivity.shared.run {
        while !Task.isCancelled { await Task.yield() }
        cancelled = true
        // Slow to stop: the erase must still wait for the end.
        try? await Task.sleep(for: .milliseconds(50))
        finished = true
    }

    await launcher.erase()?.value

    #expect(cancelled)
    #expect(finished)
    #expect(LibraryActivity.shared.isIdle)
    guard case .ready = launcher.state else { throw Failure("the new library did not open: \(launcher.state)") }
}

@MainActor
@Test func failureToEraseIsReportedAndTheLibraryIsNotOpened() async throws {
    let sandbox = try Sandbox()
    defer { sandbox.remove() }
    let launcher = LibraryLauncher(store: sandbox.store, publishesNowPlaying: false)
    // Nothing can be removed from a read-only directory.
    try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: sandbox.support.path)

    await launcher.erase()?.value

    guard case .eraseFailed(let message) = launcher.state else {
        throw Failure("the failure was not reported: \(launcher.state)")
    }
    #expect(!message.isEmpty)
}

@MainActor
@Test func erasingIsIgnoredWhileTheLibraryIsNotOpen() throws {
    let sandbox = try Sandbox()
    defer { sandbox.remove() }
    try Data("not a database".utf8).write(to: sandbox.storeURL)
    try Data("1\n".utf8).write(to: sandbox.support.appending(path: "koro-store-format"))
    let launcher = LibraryLauncher(store: sandbox.store, publishesNowPlaying: false)

    #expect(launcher.erase() == nil)
    #expect(FileManager.default.fileExists(atPath: sandbox.storeURL.path))
    #expect(!sandbox.contents(of: sandbox.documents).isEmpty)
}

@Test func confirmationAcceptsOnlyTheExactWord() {
    #expect(EraseLibraryConfirmation.accepts("DELETE"))
    #expect(!EraseLibraryConfirmation.accepts("delete"))
    #expect(!EraseLibraryConfirmation.accepts("Delete"))
    #expect(!EraseLibraryConfirmation.accepts("DELETE "))
    #expect(!EraseLibraryConfirmation.accepts(" DELETE"))
    #expect(!EraseLibraryConfirmation.accepts(""))
}
