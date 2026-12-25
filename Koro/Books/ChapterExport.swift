import Foundation
import KoroLibrary
import SwiftUI

/// The sheet that asks for a voice and a speed before audio is generated for an entry. It starts from the app's voice;
/// Start makes the choice the app's, Cancel changes nothing.
struct GenerationSheet: View {
    @ObservedObject private var ttsService = TTSService.shared
    @State private var settings = BookSpeechSettings.lastSelected()
    let onCancel: () -> Void
    let onStart: (_ voice: String, _ speed: Double) -> Void

    var body: some View {
        NavigationStack {
            Form {
                SpeechSettings(
                    voice: settings.voice, speed: settings.speed, footer: "This speed is applied to the saved audio."
                ) {
                    settings.voice = $0
                    settings.speed = $1
                }
            }
            #if os(macOS)
                .formStyle(.grouped)
                .frame(width: 480, height: 350)
            #endif
            .navigationTitle("Generate Audio")
            .inlineTitle()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", action: onCancel)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(ttsService.engines.isLoading(voice: settings.voice) ? "Loading…" : "Start") {
                        BookSpeechSettings.select(voice: settings.voice, speed: settings.speed)
                        onStart(settings.voice, settings.speed)
                    }
                    .disabled(!ttsService.canGenerate(voice: settings.voice))
                }
            }
        }
    }
}

/// Packs a chapter with its audio, text and timings into a zip for sharing.
enum ChapterExport {
    nonisolated struct Failure: LocalizedError {
        var message: String
        var errorDescription: String? { message }
    }

    /// The title as a file's name without its extension. Titles have no limit and names do, of 255 bytes on some systems,
    /// with room here for what is added to it.
    nonisolated static func fileName(for title: String) -> String {
        let safe = title.components(separatedBy: CharacterSet.alphanumerics.inverted).joined(separator: "_")
        var name = ""
        for character in safe.prefix(100) {
            guard name.utf8.count + character.utf8.count <= 200 else { break }
            name.append(character)
        }
        return name.isEmpty ? "Chapter" : name
    }

    /// Calls `completion` on the main actor with the archive, in a `ScratchFolder`, or the reason it could not be made.
    @MainActor
    static func export(_ entry: Entry, completion: @escaping @MainActor (Result<URL, Failure>) -> Void) {
        let fm = FileManager.default
        let safeTitle = fileName(for: entry.title)
        let folderURL: URL
        let archive: URL
        do {
            let scratch = try ScratchFolder.make()
            folderURL = scratch.appendingPathComponent(safeTitle)
            archive = scratch.appendingPathComponent("\(safeTitle).zip")
            do {
                try fm.createDirectory(at: folderURL, withIntermediateDirectories: true)
                try ChapterArchive.write(entry, named: safeTitle, to: folderURL)
            } catch {
                ScratchFolder.remove(containing: archive)
                throw error
            }
        } catch {
            completion(.failure(Failure(message: "Failed to create archive: \(error.localizedDescription)")))
            return
        }

        DispatchQueue.global(qos: .userInitiated).async {
            let result = Result { try zip(folderURL, to: archive) }
                .mapError { Failure(message: "Failed to create archive: \($0.localizedDescription)") }
            if case .failure = result { ScratchFolder.remove(containing: archive) }
            DispatchQueue.main.async { completion(result.map { archive }) }
        }
    }

    /// Zips `folder` and removes it.
    private nonisolated static func zip(_ folder: URL, to archive: URL) throws {
        var coordinatorError: NSError?
        var copying = Result<Void, any Error>.success(())
        NSFileCoordinator().coordinate(readingItemAt: folder, options: .forUploading, error: &coordinatorError) { zip in
            copying = Result { try FileManager.default.copyItem(at: zip, to: archive) }
        }
        if let coordinatorError { throw coordinatorError }
        try copying.get()
        try? FileManager.default.removeItem(at: folder)
    }
}
