import SwiftUI
import UIKit
import SwiftData
import UniformTypeIdentifiers
import SpeechAlignmentCore

struct AlignmentBookCreationView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var modelContext
    @StateObject private var service = AlignmentBookCreationService()

    let folder: Folder
    let onCreated: (Entry) -> Void

    @State private var audioURL: URL?
    @State private var stagingDirectory: URL?
    @State private var markdown = ""
    @State private var textFilename = ""
    @State private var manualTitle: String?
    @State private var transcriptTitle: String?
    @State private var tempo = 1.0
    @State private var picking: AlignmentInput?
    @State private var isStagingInput = false
    @State private var errorMessage: String?

    private var title: String {
        manualTitle ?? transcriptTitle ?? audioURL?.deletingPathExtension().lastPathComponent ?? ""
    }

    var body: some View {
        Form {
            Section("Book files") {
                Button {
                    picking = .audio
                } label: {
                    filePickerRow(title: "Audio", filename: audioURL?.lastPathComponent,
                                  icon: "waveform")
                }
                .disabled(service.isRunning || isStagingInput)

                Button {
                    picking = .text
                } label: {
                    filePickerRow(title: "Text", filename: textFilename.isEmpty ? nil : textFilename,
                                  icon: "doc.text")
                }
                .disabled(service.isRunning || isStagingInput)

                TextField("Book title", text: Binding(
                    get: { title },
                    set: { manualTitle = $0 }
                ))
                .disabled(service.isRunning)
            }

            Section {
                Slider(value: $tempo, in: 0.5...2, step: 0.05) {
                    Text("Audio speed")
                }
                .disabled(service.isRunning)
            } header: {
                Text("Audio speed: \(tempo, format: .number.precision(.fractionLength(1...2)))×")
            } footer: {
                Text("This speed is applied to the saved audio.")
            }

            if service.isRunning || service.stage != .idle {
                Section("Creation progress") {
                    Text(service.stage.rawValue).font(.headline)
                    ProgressView(value: service.progress)
                    if service.isRunning {
                        Button("Cancel creation", role: .destructive) { service.cancel() }
                            .disabled(!service.canCancel)
                    }
                }
            }

            Section {
                Button("Create synchronized book") {
                    startCreation()
                }
                .frame(maxWidth: .infinity, alignment: .center)
                .disabled(isStagingInput || audioURL == nil || markdown.isEmpty || title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || service.isRunning)
            } footer: {
                Text("The finished AAC/M4A and synchronized text will be saved directly in this folder.")
            }
        }
        .navigationTitle("Align audio and text")
        .navigationBarTitleDisplayMode(.inline)
        .interactiveDismissDisabled(service.isRunning || isStagingInput)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Close") { dismiss() }
                    .disabled(service.isRunning || isStagingInput)
            }
        }
        .sheet(item: $picking) { input in
            AlignmentFilePicker(input: input) { url in
                picking = nil
                guard let url else { return }
                isStagingInput = true
                Task {
                    defer { isStagingInput = false }
                    do {
                        guard input.accepts(url) else {
                            throw AlignmentError.invalidInput(input == .audio
                                ? "Choose an audio file." : "Choose a plain text or Markdown file.")
                        }
                        switch input {
                        case .audio: try await selectAudio(url)
                        case .text: try await selectText(url)
                        }
                    } catch {
                        errorMessage = error.localizedDescription
                    }
                }
            }
        }
        .alert("Couldn’t create book", isPresented: Binding(
            get: { errorMessage != nil },
            set: { if !$0 { errorMessage = nil } }
        )) {
            Button("OK", role: .cancel) { errorMessage = nil }
        } message: {
            Text(errorMessage ?? "")
        }
        .onDisappear(perform: cleanStagingDirectory)
    }

    private func filePickerRow(title: String, filename: String?, icon: String) -> some View {
        HStack {
            Label(title, systemImage: icon)
            Spacer()
            Text(filename ?? "Choose…")
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .contentShape(Rectangle())
    }

    private func selectAudio(_ url: URL) async throws {
        let (directory, copy) = try await Task.detached(priority: .utility) {
            try Self.stageAudio(from: url)
        }.value
        cleanStagingDirectory()
        stagingDirectory = directory
        audioURL = copy
    }

    private nonisolated static func stageAudio(from url: URL) throws -> (URL, URL) {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("KoroAlignmentInput-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let copy = directory.appendingPathComponent(url.lastPathComponent)
        do {
            try FileManager.default.moveItem(at: url, to: copy)
        } catch {
            try? FileManager.default.removeItem(at: directory)
            throw error
        }
        return (directory, copy)
    }

    private func selectText(_ url: URL) async throws {
        let value = try await Task.detached(priority: .utility) {
            let data = try Data(contentsOf: url)
            let text = try AlignmentTranscript.decode(data)
            return (text, try AlignmentTranscript.headerTitle(in: text))
        }.value
        markdown = value.0
        transcriptTitle = value.1
        textFilename = url.lastPathComponent
    }

    private func startCreation() {
        guard let audioURL else { return }
        Task {
            do {
                let entry = try await service.create(audioURL: audioURL, markdown: markdown,
                                                     title: title, tempo: tempo,
                                                     folder: folder, modelContext: modelContext)
                onCreated(entry)
                dismiss()
            } catch is CancellationError {
                // The service reports the cancelled stage and keeps the selected inputs for retry.
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    private func cleanStagingDirectory() {
        if let stagingDirectory {
            try? FileManager.default.removeItem(at: stagingDirectory)
        }
        stagingDirectory = nil
    }
}

private enum AlignmentInput: Identifiable {
    case audio, text

    var id: Self { self }

    func accepts(_ url: URL) -> Bool {
        let ext = url.pathExtension.lowercased()
        if self == .text && ["txt", "md", "markdown"].contains(ext) { return true }
        guard let type = UTType(filenameExtension: ext)
            ?? (try? url.resourceValues(forKeys: [.contentTypeKey]).contentType) else { return false }
        return contentTypes.contains { type.conforms(to: $0) }
    }

    var contentTypes: [UTType] {
        switch self {
        case .audio: [.audio]
        case .text: [.plainText, UTType(filenameExtension: "md") ?? .plainText]
        }
    }
}

private struct AlignmentFilePicker: UIViewControllerRepresentable {
    let input: AlignmentInput
    let onSelection: (URL?) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onSelection: onSelection)
    }

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: input.contentTypes, asCopy: true)
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ picker: UIDocumentPickerViewController, context: Context) {}

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        let onSelection: (URL?) -> Void

        init(onSelection: @escaping (URL?) -> Void) {
            self.onSelection = onSelection
        }

        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            onSelection(urls.first)
        }

        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
            onSelection(nil)
        }
    }
}
