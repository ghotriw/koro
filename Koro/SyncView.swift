import KoroLibrary
import SwiftUI

struct SyncView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(FolderSyncController.self) private var folderSync
    @ObservedObject private var logger = SyncLogger.shared
    @State private var prompts = FolderSyncPrompts()

    var body: some View {
        NavigationStack {
            List {
                FolderSyncSection(controller: folderSync, prompts: $prompts)

                if !logger.logs.isEmpty {
                    Section {
                        ScrollView {
                            LazyVStack(alignment: .leading, spacing: 2) {
                                ForEach(logger.logs) { SyncLogRow(entry: $0) }
                            }
                            .font(.caption2.monospaced())
                            .padding(.vertical, 4)
                        }
                        .frame(height: 200)
                    } header: {
                        HStack {
                            Text("Diagnostics Log")
                            Spacer()
                            Button("Copy") {
                                Clipboard.copy(logger.text)
                            }
                            .font(.caption)
                            .textCase(nil)
                            // Not in the toolbar as the cancelling action: Escape would press it.
                            Button("Clear") { logger.clear() }
                                .font(.caption)
                                .textCase(nil)
                        }
                    }
                }
            }
            .modifier(FolderSyncDialogs(controller: folderSync, prompts: $prompts))
            #if os(macOS)
                .frame(width: 480, height: 560)
                .onExitCommand { dismiss() }
            #endif
            .navigationTitle("Sync")
            .inlineTitle()
            .toolbar {
                ToolbarItem(placement: dialogConfirmationPlacement) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }
}

private struct SyncLogRow: View {
    let entry: SyncLogEntry

    private var tint: Color {
        switch entry.kind {
        case .error, .rejected: .red
        case .warning: .orange
        case .completed, .finished: .green
        default: .secondary
        }
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 4) {
            Image(systemName: entry.kind.symbolName)
                .foregroundStyle(tint)
                .frame(width: 16)
                .accessibilityLabel(entry.kind.rawValue)
            Text("[\(entry.timestamp)] \(entry.message)")
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}
