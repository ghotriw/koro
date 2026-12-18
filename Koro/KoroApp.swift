//
//  KoroApp.swift
//  Koro
//
//  Created by Andrii Honcharov on 12.05.2026.
//

import KoroModels
import SwiftData
import SwiftUI

@main
struct KoroApp: App {
    #if os(iOS)
        @UIApplicationDelegateAdaptor(KoroAppDelegate.self) private var appDelegate
    #endif

    @State private var library = LibraryLauncher()

    init() {
        // Picks up model downloads the system kept running.
        _ = ModelStore.shared

        #if os(iOS)
            // Category only; the session is activated lazily on first Play (see AudioSessionController).
            AudioSessionController.shared.configure()
        #endif
        // Print the documents directory path for easier debugging on Mac/Simulator
        if let docsPath = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first?.path {
            print("📂 DATA PATH: \(docsPath)")
        }
        if let appSupportPath = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .path
        {
            print("🗄️ DATABASE DIR: \(appSupportPath)")
        }
    }

    /// One window on every platform: the app has one library and one player, so a second window would only
    /// show the same things again. On Mac the app quits when it is closed; on iPad `Info.plist` turns off
    /// multiple scenes.
    var body: some Scene {
        #if os(macOS)
            Window("Koro", id: "library") {
                LibraryRootView(library: library)
                    .frame(minWidth: 620, minHeight: 480)
                    .formStyle(.grouped)
            }
        #else
            WindowGroup {
                LibraryRootView(library: library)
            }
        #endif
    }
}

/// Opens the store at launch. An incompatible store waits for the user's confirmation; a store that fails to open
/// is reported. Neither deletes anything by itself.
@MainActor
@Observable
final class LibraryLauncher {
    enum State {
        case ready(ModelContainer, PlaybackSession)
        case needsRecreation
        case failed(String)
    }

    private(set) var state: State
    private let store: LibraryStore

    init(store: LibraryStore = LibraryStore()) {
        self.store = store
        state = .failed("")
        launch()
    }

    private func launch() {
        switch store.plan {
        case .askBeforeRecreating:
            state = .needsRecreation
        case .open, .createFresh:
            run { try store.open() }
        }
    }

    /// The user confirmed that the library is lost.
    func recreate() {
        run { try store.recreate() }
    }

    private func run(_ open: () throws -> ModelContainer) {
        do {
            let container = try open()
            // Only now that the store has opened: finish the imports that committed and drop those that did not.
            // A failure here removes nothing and changes no book.
            _ = try? BookStorage(root: store.files.books).resolveStaging(in: container.mainContext)
            let playback = PlaybackSession(context: container.mainContext)
            playback.restoreLastEntry()
            state = .ready(container, playback)
        } catch {
            state = .failed(error.localizedDescription)
        }
    }
}

private struct LibraryRootView: View {
    let library: LibraryLauncher
    @State private var confirming = false

    var body: some View {
        switch library.state {
        case .ready(let container, let playback):
            ContentView()
                .environment(playback)
                .modelContainer(container)
        case .needsRecreation:
            VStack(spacing: 16) {
                Image(systemName: "exclamationmark.triangle")
                    .font(.largeTitle)
                    .foregroundStyle(.orange)
                Text("The library must be recreated")
                    .font(.title2.bold())
                Text(
                    "This version of Koro cannot read the library on this device. "
                        + "Continuing deletes every folder, entry, note and reading position in the app, and the "
                        + "files of the library: audio, covers and imported books. Downloaded voice models stay. "
                        + "To return to the previous version, you need a backup made by that version before updating; "
                        + "this version cannot make one of the old library. "
                        + "If you need your library, quit now and reinstall the previous version."
                )
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
                recreateButton
            }
            .padding(32)
            .frame(maxWidth: 520)
            .confirmationDialog(
                "Delete the whole library?", isPresented: $confirming, titleVisibility: .visible
            ) {
                Button("Delete the Library", role: .destructive) { library.recreate() }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("The library's audio, covers and books are deleted too. This cannot be undone.")
            }
        case .failed(let message):
            VStack(spacing: 12) {
                Image(systemName: "xmark.octagon")
                    .font(.largeTitle)
                    .foregroundStyle(.red)
                Text("The library could not be opened")
                    .font(.title2.bold())
                Text(message)
                    .multilineTextAlignment(.center)
                    .foregroundStyle(.secondary)
                Text(
                    "Nothing was deleted. Quit and open Koro again. If this repeats and you have no backup, "
                        + "keep the app's data and report the error; starting over deletes the whole library."
                )
                .font(.footnote)
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
                recreateButton
            }
            .padding(32)
            .frame(maxWidth: 520)
            .confirmationDialog(
                "Delete the whole library?", isPresented: $confirming, titleVisibility: .visible
            ) {
                Button("Delete the Library", role: .destructive) { library.recreate() }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("The library's audio, covers and books are deleted too. This cannot be undone.")
            }
        }
    }

    private var recreateButton: some View {
        Button("Delete the Library and Start Over", role: .destructive) { confirming = true }
            .buttonStyle(.borderedProminent)
            .tint(.red)
    }
}
