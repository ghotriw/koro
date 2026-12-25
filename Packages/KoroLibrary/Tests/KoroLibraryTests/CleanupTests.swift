import Foundation
import ImageIO
import SwiftData
import Testing

@testable import KoroLibrary

#if os(iOS)
    import UIKit
#else
    import AppKit
#endif

/// The app can end while a restore prepares, and nobody would know its audio from the library's own.
@MainActor
@Test(.temporaryLibrary) func aRestoreKeepsItsAudioOutOfTheLibraryUntilItIsMerged() async throws {
    func library() throws -> ModelContext {
        ModelContext(
            try ModelContainer(
                for: Schema(LibrarySchema.models), configurations: ModelConfiguration(isStoredInMemoryOnly: true)))
    }
    /// The other tests put files there too: these are told by their extension.
    func audio() throws -> Set<String> {
        Set(
            try FileManager.default.contentsOfDirectory(atPath: LibraryFiles.current.documents.path)
                .filter { $0.hasSuffix(".aiff") })
    }
    let source = try library()
    let entry = Entry(title: "Entry", body: "alpha beta")
    let file = LibraryFiles.current.documents.appending(path: "\(UUID().uuidString).aiff")
    try Data("audio".utf8).write(to: file)
    defer { try? FileManager.default.removeItem(at: file) }
    entry.audioFileName = file.lastPathComponent
    try entry.timeAudio(duration: 2, hash: FileHashing.sha256(url: file))
    source.insert(entry)
    try source.save()
    let backup = try await BackupManager.shared.createBackup(modelContext: source)
    defer { ScratchFolder.remove(containing: backup) }

    let restored = try library()
    let archive = try await BackupArchive.read(backup)
    let staging = BackupStaging(books: BookStorage())
    try await staging.prepare(archive, for: restored)
    #expect(staging.entries == [entry.id])
    #expect(try audio() == [file.lastPathComponent])
    staging.finish(isStored: false)
    await BackupStaging.remove([archive.directory])

    try await BackupManager.shared.restoreBackup(from: backup, modelContext: restored)
    let copy = try #require(try restored.fetch(FetchDescriptor<Entry>()).first?.audioFileURL)
    defer { try? FileManager.default.removeItem(at: copy) }
    #expect(try audio() == [file.lastPathComponent, copy.lastPathComponent])
    #expect(try Data(contentsOf: copy) == Data("audio".utf8))
}

@Test func onlyFoldersMadeForOneUseAreRemoved() throws {
    let folder = try ScratchFolder.make()
    let archive = folder.appending(path: "a.zip")
    try Data("a".utf8).write(to: archive)
    let own = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: own, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: own) }

    ScratchFolder.remove(containing: own.appending(path: "a.zip"))
    ScratchFolder.remove(containing: folder)
    #expect(FileManager.default.fileExists(atPath: own.path))
    #expect(FileManager.default.fileExists(atPath: archive.path))

    ScratchFolder.remove(containing: archive)
    #expect(!FileManager.default.fileExists(atPath: folder.path))
}

/// Whatever the scale of the screen.
@MainActor
@Test(.temporaryLibrary) func aCoverIsStoredWith600PixelsASideAndReadOnce() throws {
    let space = CGColorSpaceCreateDeviceRGB()
    let bitmap = try #require(
        CGContext(
            data: nil, width: 900, height: 700, bitsPerComponent: 8, bytesPerRow: 0, space: space,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    let picture = try #require(bitmap.makeImage())
    #if os(iOS)
        let image = UIImage(cgImage: picture)
    #else
        let image = NSImage(cgImage: picture, size: .zero)
    #endif
    let name = try #require(CoverImageManager.shared.saveImage(image))
    defer { CoverImageManager.shared.deleteImage(named: name) }
    let url = try #require(CoverImageManager.shared.getURL(for: name))
    let source = try #require(CGImageSourceCreateWithURL(url as CFURL, nil))
    let stored = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
    #expect(stored.width == 600 && stored.height == 600)

    let cover = try #require(CoverImageManager.shared.image(named: name))
    #expect(CoverImageManager.shared.image(named: name) === cover)
    CoverImageManager.shared.deleteImage(named: name)
    #expect(CoverImageManager.shared.image(named: name) == nil)
}
