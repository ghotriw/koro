import Foundation
import Testing

@testable import KoroModels

/// A download the system kept running across an app update that pinned another revision.
@Test func tasksThatNoLongerMatchAPackAreCancelledNotAdopted() {
    let downloader = ModelDownloader(
        configuration: .ephemeral,
        target: { name in
            name.hasPrefix("kokoro/new/")
                ? .init(
                    url: URL(string: "https://example.invalid/a")!,
                    destination: URL.temporaryDirectory.appending(path: "a"))
                : nil
        }, events: { _ in }, finishedEvents: {})
    let session = URLSession(configuration: .ephemeral)
    defer { session.invalidateAndCancel() }
    let tasks = ["kokoro/old/a.bin", "kokoro/new/a.bin"].map { name in
        let task = session.downloadTask(with: URL(string: "https://example.invalid/\(name)")!)
        task.taskDescription = name
        return task
    }
    #expect(downloader.adopt(tasks) == ["kokoro/new/a.bin"])
    #expect(!downloader.isActive("kokoro/old/a.bin"))
    #expect(tasks[0].state == .canceling || tasks[0].state == .completed)
    #expect(tasks[1].state == .suspended)
}
