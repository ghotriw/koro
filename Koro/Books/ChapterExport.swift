import Foundation
import SwiftUI

/// The sheet that asks for a voice and a speed before audio is generated for a chapter. Both readers use it; the
/// choice is remembered across them.
struct GenerationSheet: View {
    @ObservedObject private var ttsService = TTSService.shared
    @AppStorage("lastSelectedVoice") private var selectedVoice = RememberedSpeech.defaultKokoro
    @AppStorage("lastSelectedSpeed") private var selectedSpeed: Double = RememberedSpeech.defaultSpeed
    let onCancel: () -> Void
    let onStart: (_ voice: String, _ speed: Double) -> Void

    var body: some View {
        NavigationStack {
            Form {
                SpeechSettings(selectedVoice: $selectedVoice, selectedSpeed: $selectedSpeed)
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
                    Button(ttsService.isLoading(voice: selectedVoice) ? "Loading…" : "Start") {
                        onStart(selectedVoice, selectedSpeed)
                    }
                    .disabled(!ttsService.canGenerate(voice: selectedVoice))
                }
            }
        }
    }
}

/// Packs a chapter with its audio, text and timings into a zip for sharing.
enum ChapterExport {
    struct Failure: LocalizedError {
        var message: String
        var errorDescription: String? { message }
    }

    /// Calls `completion` on the main actor with the archive or the reason it could not be made.
    @MainActor
    static func export(_ entry: Entry, completion: @escaping @MainActor (Result<URL, Failure>) -> Void) {
        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try? fm.createDirectory(at: tempDir, withIntermediateDirectories: true)

        let safeTitle = entry.title.components(separatedBy: CharacterSet.alphanumerics.inverted).joined(separator: "_")
        let folderURL = tempDir.appendingPathComponent(safeTitle)
        try? fm.createDirectory(at: folderURL, withIntermediateDirectories: true)

        var exportedAudioFileName: String? = nil
        if let savedURL = entry.audioFileURL {
            let documentsURL = fm.urls(for: .documentDirectory, in: .userDomainMask)[0]
            let currentAudioURL = documentsURL.appendingPathComponent(savedURL.lastPathComponent)

            if fm.fileExists(atPath: currentAudioURL.path) {
                let ext = currentAudioURL.pathExtension
                let audioName = "\(safeTitle).\(ext)"
                exportedAudioFileName = audioName
                let destAudio = folderURL.appendingPathComponent(audioName)
                try? fm.copyItem(at: currentAudioURL, to: destAudio)
            } else {
                print("❌ Export: Audio file NOT found at: \(currentAudioURL.path)")
            }
        }

        let textFileName = "\(safeTitle).txt"
        let textURL = folderURL.appendingPathComponent(textFileName)
        try? entry.body.write(to: textURL, atomically: true, encoding: .utf8)

        var tokensFileName: String? = nil
        // Timings made for other text would be taken as the text's own on import.
        if entry.timingsAreCurrent, let tokensData = entry.tokens {
            let name = "\(safeTitle)_tokens.json"
            tokensFileName = name
            let tokensURL = folderURL.appendingPathComponent(name)
            try? tokensData.write(to: tokensURL)
        }

        let manifest: [String: Any] = [
            "version": 1,
            "title": entry.title,
            "audio_filename": exportedAudioFileName ?? "",
            "text_filename": textFileName,
            "tokens_filename": tokensFileName ?? "",
        ]
        if let manifestData = try? JSONSerialization.data(withJSONObject: manifest, options: .prettyPrinted) {
            let manifestURL = folderURL.appendingPathComponent("manifest.json")
            try? manifestData.write(to: manifestURL)
        }

        DispatchQueue.global(qos: .userInitiated).async {
            let coordinator = NSFileCoordinator()
            var coordinatorError: NSError?
            let fm = FileManager.default
            coordinator.coordinate(readingItemAt: folderURL, options: .forUploading, error: &coordinatorError) {
                zipURL in
                let finalZipURL = tempDir.appendingPathComponent("\(safeTitle).zip")
                do {
                    try fm.copyItem(at: zipURL, to: finalZipURL)
                    DispatchQueue.main.async { completion(.success(finalZipURL)) }
                } catch {
                    let message = "Failed to copy archive: \(error.localizedDescription)"
                    DispatchQueue.main.async { completion(.failure(Failure(message: message))) }
                }
            }
            if let error = coordinatorError {
                let message = "Failed to create archive: \(error.localizedDescription)"
                DispatchQueue.main.async { completion(.failure(Failure(message: message))) }
            }
        }
    }
}
