import SpeechAlignmentCore
import SwiftData
import SwiftUI
import UniformTypeIdentifiers

#if os(iOS)
    import UIKit
#else
    import AppKit
#endif

struct BookCreationView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var modelContext
    @StateObject private var service = AlignmentBookCreationService()

    private let target: BookTarget

    init(folder: Folder, onCreated: @escaping (Entry) -> Void) {
        target = .new(folder)
        self.onCreated = onCreated
    }

    init(aligning entry: Entry) {
        target = .existing(entry)
        _mode = State(initialValue: .alignment)
        // A chapter's text is its document: it is aligned as it is and never shown or replaced here.
        _markdown = State(initialValue: entry.contentKind == .document ? "" : entry.body)
        onCreated = { _ in }
    }

    private var aligningChapter: Bool {
        if case .existing(let entry) = target { return entry.contentKind == .document }
        return false
    }

    private var aligningExisting: Bool {
        if case .existing = target { return true }
        return false
    }

    let onCreated: (Entry) -> Void

    @State private var audioURL: URL?
    @State private var stagingDirectory: URL?
    @State private var markdown = ""
    @State private var textFilename = ""
    @State private var manualTitle: String?
    @State private var tempo = 1.0
    @State private var picking: BookInput?
    @State private var isStagingInput = false
    @State private var errorMessage: String?

    private enum Mode: String, CaseIterable {
        case text = "Text only"
        case speech = "Generate"
        case alignment = "Align"
    }

    @State private var mode = Mode.text
    @State private var creation: Task<Void, Never>?
    @State private var cancelling = false
    @State private var confirmingAlignmentChanges = false
    @State private var replacingText = false
    @ObservedObject private var speech = TTSService.shared
    @AppStorage("lastSelectedVoice") private var voice = RememberedSpeech.defaultKokoro
    @AppStorage("lastSelectedSpeed") private var speed = RememberedSpeech.defaultSpeed

    private var title: String {
        if case .existing(let entry) = target { return entry.title }
        if let manualTitle { return manualTitle }
        if let inferred = try? AlignmentTranscript.headerTitle(in: markdown) { return inferred }
        if mode == .alignment, let audioURL {
            return audioURL.deletingPathExtension().lastPathComponent
        }
        return (textFilename as NSString).deletingPathExtension
    }

    private var busy: Bool { creation != nil || isStagingInput }

    private var canCreate: Bool {
        guard !busy, aligningExisting || !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
            aligningChapter || markdown.contains(where: { !$0.isWhitespace })
        else { return false }
        switch mode {
        case .speech: return speech.canGenerate(voice: voice)
        case .alignment: return audioURL != nil
        case .text: return true
        }
    }

    var body: some View {
        Form {
            if aligningExisting {
                Text(title)
                    .font(.headline)
                    #if os(macOS)
                        .fixedSize(horizontal: false, vertical: true)
                    #endif
            } else {
                Section {
                    TextField("Title", text: Binding(get: { title }, set: { manualTitle = $0 }))
                        .font(.headline)
                        #if os(macOS)
                            .multilineTextAlignment(.leading)
                        #endif
                    Button {
                        if markdown.isEmpty { picking = .text } else { replacingText = true }
                    } label: {
                        filePickerRow(
                            title: "Text file", filename: textFilename.isEmpty ? nil : textFilename,
                            icon: "doc.text")
                    }
                    TextEditor(text: $markdown)
                        #if os(macOS)
                            .frame(height: 128)
                        #else
                            .frame(height: 190)
                        #endif
                        .accessibilityLabel("Entry text")
                        .overlay(alignment: .topLeading) {
                            if markdown.isEmpty {
                                Text("Type or paste text here…")
                                    .foregroundStyle(.tertiary)
                                    .padding(.horizontal, 5).padding(.vertical, 8)
                                    .allowsHitTesting(false)
                            }
                        }
                } footer: {
                    Text("You can edit imported TXT and Markdown files here.")
                }
            }

            Section("Audio") {
                if !aligningExisting {
                    Picker("Audio", selection: $mode) {
                        ForEach(Mode.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                    }
                    .pickerStyle(.segmented)
                }
                if mode == .alignment {
                    Button {
                        picking = .audio
                    } label: {
                        filePickerRow(
                            title: "Audio file", filename: audioURL?.lastPathComponent,
                            icon: "waveform")
                    }
                }
            }

            if mode == .speech {
                SpeechSettings(selectedVoice: $voice, selectedSpeed: $speed)
            } else if mode == .alignment {
                AudioSpeedSection(speed: $tempo)
            }
        }
        .scrollDismissesKeyboard(.interactively)
        .disabled(busy)
        #if os(macOS)
            .formStyle(.grouped)
            .frame(width: 540, height: 408)
        #endif
        .navigationTitle(aligningExisting ? "Align Audio" : "New Entry")
        .inlineTitle()
        .interactiveDismissDisabled(busy)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Cancel") { dismiss() }.disabled(busy)
            }
            ToolbarItem(placement: .confirmationAction) {
                Button(mode == .text ? "Save" : mode.rawValue) { startCreation() }
                    .disabled(!canCreate)
            }
        }
        .safeAreaInset(edge: .bottom) {
            if isStagingInput {
                ProgressView("Loading file…").padding()
            } else if let creation {
                VStack(spacing: 12) {
                    if mode == .alignment {
                        AudioProgress(stage: service.stage.rawValue, progress: service.progress)
                    } else if mode == .speech {
                        SpeechProgress()
                    }
                    Button(
                        cancelling ? "Cancelling…" : (aligningExisting ? "Cancel alignment" : "Cancel creation"),
                        role: .destructive
                    ) {
                        cancelling = true
                        if mode == .alignment { service.cancel() } else { creation.cancel() }
                    }
                    .disabled(cancelling || (mode == .alignment && !service.canCancel))
                }
                .padding()
                .background(.regularMaterial)
            }
        }
        .confirmationDialog(
            "Replace the saved text during alignment?",
            isPresented: $confirmingAlignmentChanges, titleVisibility: .visible
        ) {
            Button("Replace Text and Align", role: .destructive) {
                startCreation(replaceText: true)
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(
                "If alignment succeeds, the saved text will permanently lose any header directives, leading blank lines and speech-control markers. Keep a copy of the original if you need them later."
            )
        }
        .confirmationDialog(
            "Replace the current text with a file?", isPresented: $replacingText,
            titleVisibility: .visible
        ) {
            Button("Choose replacement…", role: .destructive) { picking = .text }
        }
        #if os(macOS)
            .onChange(of: picking) { _, input in
                guard let input else { return }
                let panel = NSOpenPanel()
                panel.allowedContentTypes = input.contentTypes
                panel.begin { response in
                    select(input, url: response == .OK ? panel.url : nil)
                }
            }
        #else
            .sheet(item: $picking) { input in
                BookFilePicker(input: input) { select(input, url: $0) }
            }
        #endif
        .alert(
            aligningExisting ? "Couldn’t align audio" : "Couldn’t create book",
            isPresented: Binding(
                get: { errorMessage != nil },
                set: { if !$0 { errorMessage = nil } }
            )
        ) {
            Button("OK", role: .cancel) { errorMessage = nil }
        } message: {
            Text(errorMessage ?? "")
        }
        .onDisappear(perform: cleanStagingDirectory)
    }

    private func select(_ input: BookInput, url: URL?) {
        picking = nil
        guard let url else { return }
        isStagingInput = true
        Task {
            #if os(macOS)
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            #endif
            defer { isStagingInput = false }
            do {
                guard input.accepts(url) else {
                    throw AlignmentError.invalidInput(
                        input == .audio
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

    private func filePickerRow(title: String, filename: String?, icon: String) -> some View {
        HStack {
            Label(title, systemImage: icon)
                #if os(macOS)
                    .fixedSize()
                #endif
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
            .appendingPathComponent("KoroBookInput-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let copy = directory.appendingPathComponent(url.lastPathComponent)
        do {
            #if os(macOS)
                try FileManager.default.copyItem(at: url, to: copy)
            #else
                try FileManager.default.moveItem(at: url, to: copy)
            #endif
        } catch {
            try? FileManager.default.removeItem(at: directory)
            throw error
        }
        return (directory, copy)
    }

    private func selectText(_ url: URL) async throws {
        markdown = try await Task.detached(priority: .utility) {
            try AlignmentTranscript.decode(Data(contentsOf: url))
        }.value
        textFilename = url.lastPathComponent
        if manualTitle?.isEmpty == true { manualTitle = nil }
    }

    private func startCreation(replaceText: Bool = false) {
        creation = LibraryActivity.shared.run {
            defer {
                creation = nil
                cancelling = false
            }
            do {
                let entry: Entry
                let name = title.trimmingCharacters(in: .whitespacesAndNewlines)
                if mode == .alignment {
                    guard let audioURL else { return }
                    entry = try await service.create(
                        audioURL: audioURL, markdown: markdown,
                        title: name, tempo: tempo,
                        target: target, replaceText: replaceText,
                        modelContext: modelContext)
                } else {
                    guard case .new(let folder) = target else { return }
                    entry = Entry(title: name, body: markdown)
                    if mode == .speech {
                        try await speech.generateAudio(for: entry, voiceName: voice, speed: speed)
                    } else {
                        entry.recordBodyIdentity()
                    }
                    entry.sortOrder = (folder.entries.map(\.sortOrder).max() ?? -1) + 1
                    entry.folder = folder
                    modelContext.insert(entry)
                    do {
                        try modelContext.save()
                    } catch {
                        if let url = entry.audioFileURL { try? FileManager.default.removeItem(at: url) }
                        modelContext.delete(entry)
                        throw error
                    }
                }
                onCreated(entry)
                dismiss()
            } catch is AlignmentBookCreationService.TextReplacementRequired {
                confirmingAlignmentChanges = true
            } catch is CancellationError {
                // Keep the draft and staged audio available for retry.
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

private enum BookInput: Identifiable {
    case audio, text

    var id: Self { self }

    func accepts(_ url: URL) -> Bool {
        let ext = url.pathExtension.lowercased()
        if self == .text && ["txt", "md", "markdown"].contains(ext) { return true }
        guard
            let type = UTType(filenameExtension: ext)
                ?? (try? url.resourceValues(forKeys: [.contentTypeKey]).contentType)
        else { return false }
        return contentTypes.contains { type.conforms(to: $0) }
    }

    var contentTypes: [UTType] {
        switch self {
        case .audio: [.audio]
        case .text: [.plainText, UTType(filenameExtension: "md") ?? .plainText]
        }
    }
}

#if os(iOS)
    private struct BookFilePicker: UIViewControllerRepresentable {
        let input: BookInput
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
#endif
