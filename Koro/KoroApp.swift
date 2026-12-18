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

    private let container: ModelContainer
    private let playback: PlaybackSession

    init() {
        do {
            container = try ModelContainer(for: Folder.self, Entry.self, Tombstone.self, Note.self)
        } catch {
            fatalError("Failed to open the library: \(error)")
        }
        playback = PlaybackSession(context: container.mainContext)
        playback.restoreLastEntry()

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
                ContentView()
                    .frame(minWidth: 620, minHeight: 480)
                    .formStyle(.grouped)
                    .environment(playback)
            }
            .modelContainer(container)
        #else
            WindowGroup {
                ContentView()
                    .environment(playback)
            }
            .modelContainer(container)
        #endif
    }
}
