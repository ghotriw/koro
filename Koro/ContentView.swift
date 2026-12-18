//
//  ContentView.swift
//  Koro
//
//  Created by Andrii Honcharov on 12.05.2026.
//

import SwiftData
import SwiftUI

struct ContentView: View {
    @Environment(\.modelContext) private var modelContext
    @Environment(\.scenePhase) private var scenePhase
    @Environment(PlaybackSession.self) private var session
    @Query private var entries: [Entry]
    @Query private var folders: [Folder]

    var body: some View {
        LibraryView()
            .onChange(of: scenePhase) { _, phase in
                session.sceneDidChange(to: phase)
            }
            .task {
                await startupMaintenance()
            }
    }

    @MainActor
    private func startupMaintenance() async {
        // Backfill missing audio/cover hashes for sync
        FileHashing.backfillHashes(entries: entries, folders: folders)

        // Vacuum tombstones older than 30 days
        let cutoff = Date.now.addingTimeInterval(-30 * 24 * 3600)
        let descriptor = FetchDescriptor<Tombstone>(
            predicate: #Predicate { $0.deletedAt < cutoff }
        )
        if let stale = try? modelContext.fetch(descriptor) {
            stale.forEach { modelContext.delete($0) }
        }
    }
}

#Preview {
    let container = try! ModelContainer(
        for: Folder.self, Entry.self, Tombstone.self, Note.self, BookManifest.self, EntryContent.self,
        configurations: ModelConfiguration(isStoredInMemoryOnly: true))
    ContentView()
        .environment(PlaybackSession(context: container.mainContext))
        .modelContainer(container)
}
