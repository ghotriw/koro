import BookImport
import KoroLibrary
import SwiftUI

/// The whole text of an auxiliary chapter (a note, an appendix: `isPrimary == false`), read-only. It is not part of
/// the book's scroll. Opening it touches no reading state: it does not tell the session the chapter is being read
/// and saves no place, so Resume never leads here.
struct AuxiliaryChapterText: View {
    let entry: Entry

    /// What the view shows: the chapter's text, from its start.
    static func text(of entry: Entry) -> String { entry.projection.text }

    var body: some View {
        if let problem = entry.documentProblem {
            ContentUnavailableView(
                "This chapter cannot be opened", systemImage: "exclamationmark.triangle",
                description: Text(problem))
        } else {
            ScrollView {
                Text(Self.text(of: entry))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding()
            }
        }
    }
}

/// The chapter in a sheet, as a note reference shows its text.
struct AuxiliaryChapterSheet: View {
    let entry: Entry
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            AuxiliaryChapterText(entry: entry)
                .keepsInLibrary([entry.id])
                .navigationTitle(entry.title)
                .inlineTitle()
                .toolbar {
                    ToolbarItem(placement: dialogConfirmationPlacement) { Button("Done") { dismiss() } }
                }
                #if os(macOS)
                    .frame(width: 480, height: 320)
                #endif
        }
        .presentationDetents([.medium, .large])
    }
}

/// Where a way to an auxiliary chapter other than the book screen leads (a note, the mini-player): the same text as
/// a screen of its own.
struct AuxiliaryChapterScreen: View {
    let entry: Entry

    var body: some View {
        AuxiliaryChapterText(entry: entry)
            .navigationTitle(entry.title)
            .inlineTitle()
    }
}
