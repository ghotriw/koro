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

    var body: some Scene {
        WindowGroup {
            ContentView()
                #if os(macOS)
                    .frame(minWidth: 620, minHeight: 480)
                    .formStyle(.grouped)
                #endif
        }
        .modelContainer(for: [Folder.self, Entry.self, Tombstone.self, Note.self])
    }
}
