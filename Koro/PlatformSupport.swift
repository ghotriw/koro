import KoroLibrary
import SwiftUI
import UniformTypeIdentifiers

#if os(macOS)
    import AppKit
#else
    import UIKit
#endif

extension Image {
    init(platformImage: PlatformImage) {
        #if os(macOS)
            self.init(nsImage: platformImage)
        #else
            self.init(uiImage: platformImage)
        #endif
    }
}

extension View {
    @ViewBuilder func inlineTitle() -> some View {
        #if os(iOS)
            navigationBarTitleDisplayMode(.inline)
        #else
            self
        #endif
    }
}

extension View {
    /// Of an editor in a sheet with a draft that is not saved: a swipe does not close it, and `isAsking` asks whether to
    /// give the draft up.
    func asksBeforeDiscarding(
        _ hasChanges: Bool, isAsking: Binding<Bool>, discard: @escaping () -> Void
    ) -> some View {
        interactiveDismissDisabled(hasChanges)
            .confirmationDialog("Discard your changes?", isPresented: isAsking, titleVisibility: .visible) {
                Button("Discard Changes", role: .destructive, action: discard)
                Button("Keep Editing", role: .cancel) {}
            }
    }
}

/// A file that another app opened in Koro. iOS gives a copy in Documents/Inbox, which only the app can delete.
enum OpenedFile {
    static let inbox = URL.documentsDirectory.appending(path: "Inbox")

    static func copies(in inbox: URL = inbox) -> [URL] {
        (try? FileManager.default.contentsOfDirectory(at: inbox, includingPropertiesForKeys: nil)) ?? []
    }

    /// Deletes those of `copies` that are not `received`. Compared by name, as the same path can be written in two ways.
    static func discard(_ copies: [URL], except received: [URL], inbox: URL = inbox) {
        let names = Set(received.map(\.lastPathComponent))
        for copy in copies where !names.contains(copy.lastPathComponent) { discard(copy, inbox: inbox) }
    }

    /// Deletes `url` if it is such a copy. Any other file is the user's own.
    static func discard(_ url: URL, inbox: URL = inbox) {
        let folder = url.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL
        guard folder.path == inbox.resolvingSymlinksInPath().standardizedFileURL.path else { return }
        try? FileManager.default.removeItem(at: url)
    }
}

/// Backups that another app opened in Koro. The user is asked about one after another.
struct OpenedBackups {
    private(set) var waiting: [URL] = []
    /// The one the user is asked about.
    private(set) var asked: URL?

    mutating func add(_ files: [URL]) {
        waiting += files.filter { $0.pathExtension.lowercased() == UTType.korobackup.preferredFilenameExtension }
    }

    mutating func askAboutNext() {
        guard asked == nil, !waiting.isEmpty else { return }
        asked = waiting.removeFirst()
    }

    mutating func answered() { asked = nil }
}

enum Clipboard {
    static func copy(_ text: String) {
        #if os(macOS)
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
        #else
            UIPasteboard.general.string = text
        #endif
    }
}

var dialogConfirmationPlacement: ToolbarItemPlacement {
    #if os(macOS)
        .confirmationAction
    #else
        .primaryAction
    #endif
}
