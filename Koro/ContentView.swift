//
//  ContentView.swift
//  Koro
//
//  Created by Andrii Honcharov on 12.05.2026.
//

import KoroLibrary
import SwiftData
import SwiftUI

struct ContentView: View {
    @Environment(\.scenePhase) private var scenePhase
    @Environment(PlaybackSession.self) private var session
    @Environment(LibraryLauncher.self) private var library: LibraryLauncher?

    var body: some View {
        LibraryView()
            .onChange(of: scenePhase) { _, phase in
                session.sceneDidChange(to: phase)
                // After the place was saved, so that it goes too.
                library?.sceneDidChange(to: phase)
                #if os(iOS)
                    // The running job is cancelled and queued again before the background task expires; the queue
                    // resumes when the app is active again.
                    if phase == .background { AudioQueue.shared.suspend() }
                    if phase == .active { AudioQueue.shared.resume() }
                #endif
            }
            // The change to active can come before this view.
            .onAppear { if scenePhase == .active { library?.sceneDidChange(to: .active) } }
    }
}

#Preview {
    let container = try! ModelContainer(
        for: Folder.self, Entry.self, Tombstone.self, Note.self, BookManifest.self, EntryContent.self,
        configurations: ModelConfiguration(isStoredInMemoryOnly: true))
    let (activity, itemsInUse) = (LibraryActivity(), ItemsInUse())
    ContentView()
        .environment(PlaybackSession(context: container.mainContext))
        .environment(activity)
        .environment(itemsInUse)
        .environment(
            FolderSyncController(
                access: SyncFolderAccess(), deviceID: { nil }, activity: activity, itemsInUse: itemsInUse)
        )
        .modelContainer(container)
}
