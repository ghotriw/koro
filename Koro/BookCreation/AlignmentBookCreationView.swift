import SwiftUI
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
    @State private var title = ""
    @State private var titleWasEdited = false
    @State private var tempoText = "1.0"
    @State private var pickingAudio = false
    @State private var pickingText = false
    @State private var isStagingInput = false
    @State private var errorMessage: String?

    private var tempo: Double? {
        guard let value = Double(tempoText), value.isFinite, (0.5...2).contains(value) else { return nil }
        return value
    }

    private var markdownType: UTType {
        UTType(filenameExtension: "md") ?? .plainText
    }

    var body: some View {
        Form {
            Section("Book files") {
                Button {
                    pickingAudio = true
                } label: {
                    filePickerRow(title: "Audio", filename: audioURL?.lastPathComponent,
                                  icon: "waveform")
                }
                .disabled(service.isRunning || isStagingInput)

                Button {
                    pickingText = true
                } label: {
                    filePickerRow(title: "Text", filename: textFilename.isEmpty ? nil : textFilename,
                                  icon: "doc.text")
                }
                .disabled(service.isRunning || isStagingInput)

                TextField("Book title", text: $title)
                    .onChange(of: title) { _, _ in titleWasEdited = true }

                HStack {
                    Text("Playback tempo")
                    Spacer()
                    TextField("1.0", text: $tempoText)
                        .keyboardType(.decimalPad)
                        .multilineTextAlignment(.trailing)
                        .frame(width: 80)
                }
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
                .disabled(isStagingInput || audioURL == nil || markdown.isEmpty || title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || tempo == nil || service.isRunning)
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
        .fileImporter(isPresented: $pickingAudio, allowedContentTypes: [.audio], allowsMultipleSelection: false) { result in
            guard case .success(let urls) = result, let url = urls.first else {
                if case .failure(let error) = result { errorMessage = error.localizedDescription }
                else { errorMessage = "No audio file was selected" }
                return
            }
            isStagingInput = true
            Task {
                defer { isStagingInput = false }
                do { try await selectAudio(url) }
                catch { errorMessage = error.localizedDescription }
            }
        }
        .fileImporter(isPresented: $pickingText,
                      allowedContentTypes: [.plainText, markdownType],
                      allowsMultipleSelection: false) { result in
            guard case .success(let urls) = result, let url = urls.first else {
                if case .failure(let error) = result { errorMessage = error.localizedDescription }
                else { errorMessage = "No text file was selected" }
                return
            }
            isStagingInput = true
            Task {
                defer { isStagingInput = false }
                do { try await selectText(url) }
                catch { errorMessage = error.localizedDescription }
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
        if !titleWasEdited { title = url.deletingPathExtension().lastPathComponent }
    }

    private nonisolated static func stageAudio(from url: URL) throws -> (URL, URL) {
        let gotAccess = url.startAccessingSecurityScopedResource()
        defer { if gotAccess { url.stopAccessingSecurityScopedResource() } }
        guard gotAccess else {
            throw AlignmentError.invalidInput("Koro could not access the selected audio file")
        }
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("KoroAlignmentInput-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let copy = directory.appendingPathComponent(url.lastPathComponent)
        do {
            try FileManager.default.copyItem(at: url, to: copy)
        } catch {
            try? FileManager.default.removeItem(at: directory)
            throw error
        }
        return (directory, copy)
    }

    private func selectText(_ url: URL) async throws {
        let value = try await Task.detached(priority: .utility) {
            let gotAccess = url.startAccessingSecurityScopedResource()
            defer { if gotAccess { url.stopAccessingSecurityScopedResource() } }
            guard gotAccess else {
                throw AlignmentError.invalidInput("Koro could not access the selected text file")
            }
            let data = try Data(contentsOf: url)
            guard let text = String(data: data, encoding: .utf8)
                    ?? String(data: data, encoding: .utf16)
                    ?? String(data: data, encoding: .utf16LittleEndian) else {
                throw AlignmentError.invalidInput("The text file must be UTF-8 or UTF-16")
            }
            return text
        }.value
        markdown = value
        textFilename = url.lastPathComponent
        if !titleWasEdited, let directiveTitle = try AlignmentTranscript.prepare(markdown: value).title {
            title = directiveTitle
        }
    }

    private func startCreation() {
        guard let audioURL, let tempo else { return }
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
