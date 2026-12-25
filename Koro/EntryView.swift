import BookImport
import KoroLibrary
import SwiftData
import SwiftUI

struct EntryEditView: View {
    @Environment(\.modelContext) private var modelContext
    @Environment(\.dismiss) private var dismiss

    let entry: Entry
    /// What the user started from: only what they changed is saved, over what a sync may have brought meanwhile.
    @State private var started: (title: String, body: String)

    @State private var title: String
    @State private var bodyText: String
    @State private var confirmsDeletingRecording = false
    @State private var saveError: String?
    @State private var confirmsDiscarding = false
    private var hasChanges: Bool { title != started.title || bodyText != started.body }

    init(entry: Entry) {
        self.entry = entry
        _started = State(initialValue: (entry.title, entry.body))
        _title = State(initialValue: entry.title)
        _bodyText = State(initialValue: entry.body)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            TextField("Title", text: $title)
                .font(.title3)
                .padding(.horizontal)
                .padding(.vertical, 12)

            Divider()

            TextEditor(text: $bodyText)
                .scrollContentBackground(.hidden)
                .padding(.horizontal, 12)
                .padding(.top, 8)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        #if os(iOS)
            .background(Color(UIColor.systemGroupedBackground))
        #endif
        #if os(macOS)
            .frame(width: 540, height: 365)
        #endif
        .keepsInLibrary([entry.id])
        .navigationTitle("Edit Entry")
        .inlineTitle()
        .asksBeforeDiscarding(hasChanges, isAsking: $confirmsDiscarding) { dismiss() }
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Cancel") { if hasChanges { confirmsDiscarding = true } else { dismiss() } }
            }
            ToolbarItem(placement: .confirmationAction) {
                Button("Save") { save() }
                    .disabled(title.isEmpty || bodyText.isEmpty)
            }
        }
        .alert("Delete the Recording?", isPresented: $confirmsDeletingRecording) {
            Button("Save and Delete Recording", role: .destructive) {
                save(deletingRecording: true)
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(
                "Nothing in the new text matches the recording, so it cannot be played with this text. "
                    + "It is deleted on your other devices too when they sync.")
        }
        .alert(
            "Couldn’t Save the Entry",
            isPresented: Binding(get: { saveError != nil }, set: { if !$0 { saveError = nil } })
        ) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(saveError ?? "")
        }
    }

    /// Closes the editor once the change is stored; otherwise the draft stays.
    private func save(deletingRecording: Bool = false) {
        let titleChanged = title != started.title && title != entry.title
        let bodyChanged = bodyText != started.body && bodyText != entry.body
        do {
            try LibraryCommands.edit(
                entry, title: titleChanged ? title : nil, body: bodyChanged ? bodyText : nil,
                deletingRecording: deletingRecording, in: modelContext)
            dismiss()
        } catch is AudioLibrary.RecordingWouldBeLost {
            confirmsDeletingRecording = true
        } catch {
            saveError = error.localizedDescription
        }
    }
}
