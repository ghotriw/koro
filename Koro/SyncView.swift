import SwiftUI

struct SyncView: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var logger = SyncLogger.shared

    var body: some View {
        NavigationStack {
            List {
                FolderSyncSection(controller: .shared)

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
                        }
                    }
                }
            }
            #if os(macOS)
                .frame(width: 480, height: 560)
            #endif
            .navigationTitle("Sync")
            .inlineTitle()
            .toolbar {
                ToolbarItem(placement: dialogConfirmationPlacement) {
                    Button("Done") { dismiss() }
                }
                ToolbarItem(placement: .cancellationAction) {
                    if !logger.logs.isEmpty {
                        Button("Clear") { logger.clear() }
                    }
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
