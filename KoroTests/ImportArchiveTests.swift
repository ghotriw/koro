import Foundation
import SwiftData
import Testing
import ZIPFoundation

@testable import Koro

/// A crafted name or link must not pull the app's own files into an entry or a cover.
@MainActor
@Test(arguments: [
    ("text_filename", "../../secret"), ("tokens_filename", "../../secret"), ("audio_filename", "../../secret"),
    ("coverImageName", "../../secret"), ("audio_filename", "link"),
])
func restoreRejectsFilesOutsideTheArchive(key: String, name: String) async throws {
    let fm = FileManager.default
    let root = URL.temporaryDirectory.appending(path: "escape-\(UUID().uuidString)")
    let dir = root.appending(path: "backup")
    for folder in ["texts", "audio"] {
        try fm.createDirectory(at: dir.appending(path: folder), withIntermediateDirectories: true)
    }
    defer { try? fm.removeItem(at: root) }
    let secret = root.appending(path: "secret")
    try Data("private".utf8).write(to: secret)
    try fm.createSymbolicLink(at: dir.appending(path: "audio/link"), withDestinationURL: secret)
    try Data("body".utf8).write(to: dir.appending(path: "texts/body.txt"))
    var item: [String: Any] = [
        "type": key == "coverImageName" ? "folder" : "entry", "id": UUID().uuidString, "name": "Folder",
        "title": "Title", "updatedAt": 100.0, "text_filename": "body.txt",
    ]
    item[key] = name
    let manifest = BackupManager.header.merging(["items": [item]]) { $1 }
    try JSONSerialization.data(withJSONObject: manifest).write(to: dir.appending(path: "manifest.json"))
    // Unlike the file coordinator, this keeps the link a link.
    let archive = root.appending(path: "backup.korobackup")
    try fm.zipItem(at: dir, to: archive)

    let context = ModelContext(
        try ModelContainer(
            for: Folder.self, Koro.Entry.self, Tombstone.self, Note.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true)))
    await #expect(throws: (any Error).self) {
        try await BackupManager.shared.restoreBackup(from: archive, modelContext: context)
    }

    #expect(try context.fetch(FetchDescriptor<Koro.Entry>()).isEmpty)
    #expect(try context.fetch(FetchDescriptor<Folder>()).isEmpty)
    #expect(try Data(contentsOf: secret) == Data("private".utf8))
}
