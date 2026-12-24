import Foundation
import SwiftData
import Testing
import ZIPFoundation

@testable import KoroLibrary

/// A crafted name or link must not pull the app's own files into an entry or a cover.
@MainActor
@Test(
    .temporaryLibrary,
    arguments: [
        ("text", "../../secret"), ("tokens", "../../secret"), ("audio", "../../secret"), ("cover", "../../secret"),
        ("audio", "link"), ("audio", "link outside"),
    ])
func restoreRejectsFilesOutsideTheArchive(kind: String, name: String) async throws {
    let fm = FileManager.default
    let root = URL.temporaryDirectory.appending(path: "escape-\(UUID().uuidString)")
    let dir = root.appending(path: "backup")
    for folder in ["texts", "audio"] {
        try fm.createDirectory(at: dir.appending(path: folder), withIntermediateDirectories: true)
    }
    defer { try? fm.removeItem(at: root) }
    let secret = root.appending(path: "secret")
    try Data("private".utf8).write(to: secret)
    try Data("audio".utf8).write(to: dir.appending(path: "audio/real.m4a"))
    if name.hasPrefix("link") {
        try fm.createSymbolicLink(
            atPath: dir.appending(path: "audio/\(name)").path,
            withDestinationPath: name == "link" ? "real.m4a" : secret.path)
    }
    try Data("body".utf8).write(to: dir.appending(path: "texts/body.txt"))
    var manifest = BackupManifest()
    if kind == "cover" {
        manifest.folders = [.init(record: FolderRecord(Folder(name: "Folder")), coverFile: name)]
    } else {
        var item = BackupManifest.EntryItem(
            record: EntryRecord(KoroLibrary.Entry(title: "Title", body: "body")), textFile: "body.txt")
        switch kind {
        case "text": item.textFile = name
        case "tokens": item.tokensFile = name
        default: item.audioFile = name
        }
        manifest.entries = [item]
    }
    try manifest.encoded().write(to: dir.appending(path: "manifest.json"))
    // Unlike the file coordinator, this keeps the link a link.
    let archive = root.appending(path: "backup.korobackup")
    try fm.zipItem(at: dir, to: archive)

    let context = ModelContext(
        try ModelContainer(
            for: Folder.self, KoroLibrary.Entry.self, Tombstone.self, Note.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true)))
    let error = await #expect(throws: (any Error).self) {
        try await BackupManager.shared.restoreBackup(from: archive, modelContext: context)
    }
    // Unpacking already refuses a link that leads outside.
    if name != "link outside" { #expect(error?.localizedDescription == "Invalid file path") }

    #expect(try context.fetch(FetchDescriptor<KoroLibrary.Entry>()).isEmpty)
    #expect(try context.fetch(FetchDescriptor<Folder>()).isEmpty)
    #expect(try Data(contentsOf: secret) == Data("private".utf8))
}
