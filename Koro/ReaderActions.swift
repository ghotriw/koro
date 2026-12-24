import BookImport
import KoroLibrary
import SwiftData
import SwiftUI

/// What the reader of one entry and the reader of a whole book do in the same way: add a note, open a note reference
/// and share a chapter, with what the screen then shows. The readers find the chapter and the place in it.
@Observable
final class ReaderActions {
    var errorMessage: String?
    var toast: ToastMessage?
    /// The text of the note reference the reader tapped, shown read-only.
    fileprivate(set) var openedNote: NoteSheetContent?
    fileprivate(set) var isSharing = false
    private(set) var isExporting = false
    private(set) var exported: [URL] = []

    /// - Parameter range: in the text of `identity`, the chapter's own.
    func addNote(
        quote: String, range: NSRange, in identity: TextIdentity, to entryID: UUID, context: ModelContext,
        save: (ModelContext) throws -> Void = { try $0.save() }
    ) {
        do {
            try LibraryCommands.addNote(
                quote: quote, range: range, in: identity, to: entryID, in: context, save: save)
        } catch {
            errorMessage = "The note could not be added: \(error.localizedDescription)"
            return
        }
        #if os(iOS)
            UINotificationFeedbackGenerator().notificationOccurred(.success)
        #endif
        toast = ToastMessage("Added to Notes")
    }

    /// Opens the text of the note reference at `offset` of `entry`, whatever its label holds and whichever chapter has
    /// the note. Ordinary links do nothing. Returns whether there was a note reference.
    func openNoteReference(at offset: Int, in entry: Entry, context: ModelContext) -> Bool {
        guard let tapped = TappedNoteReference(at: offset, in: entry), let document = try? entry.chapterDocument()
        else { return false }
        let text =
            NoteReferenceText.resolve(tapped.reference, in: document, context: context)
            ?? "This note could not be found."
        openedNote = NoteSheetContent(label: tapped.reference.label, text: text)
        return true
    }

    /// Makes the chapter's archive, then opens the share sheet.
    func share(_ entry: Entry) {
        isExporting = true
        errorMessage = nil
        ChapterExport.export(entry) { result in
            self.isExporting = false
            switch result {
            case .success(let url):
                self.exported = [url]
                self.isSharing = true
            case .failure(let error):
                self.errorMessage = error.localizedDescription
            }
        }
    }
}

extension View {
    /// The error, the note and the share sheet of `actions`. The toast is not here: it stands in the readers' bottom bar.
    func presents(_ actions: ReaderActions) -> some View { modifier(ReaderActionsPresentation(actions: actions)) }
}

private struct ReaderActionsPresentation: ViewModifier {
    @Bindable var actions: ReaderActions

    func body(content: Content) -> some View {
        content
            .alert(
                "Error",
                isPresented: Binding(
                    get: { actions.errorMessage != nil }, set: { if !$0 { actions.errorMessage = nil } })
            ) {
                Button("OK", role: .cancel) { actions.errorMessage = nil }
            } message: {
                Text(actions.errorMessage ?? "")
            }
            .sheet(item: $actions.openedNote) { content in
                NoteReferenceSheet(content: content)
                    .presentationDetents([.medium, .large])
            }
            .sheet(isPresented: $actions.isSharing) { ShareSheet(activityItems: actions.exported) }
    }
}

struct NoteSheetContent: Identifiable, Equatable {
    let id = UUID()
    let label: String
    let text: String
}

/// A read-only sheet with the text of a note reference, whichever chapter holds the note.
private struct NoteReferenceSheet: View {
    let content: NoteSheetContent
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                Text(content.text)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding()
            }
            .navigationTitle("Note \(content.label)")
            .inlineTitle()
            .toolbar {
                ToolbarItem(placement: dialogConfirmationPlacement) { Button("Done") { dismiss() } }
            }
            #if os(macOS)
                .frame(width: 480, height: 320)
            #endif
        }
    }
}
