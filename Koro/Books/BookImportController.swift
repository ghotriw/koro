import BookImport
import KoroLibrary
import SwiftData
import SwiftUI
import UniformTypeIdentifiers

/// The state of the one import the library can run at a time, for the banner that shows it.
@MainActor
@Observable
final class BookImportController {
    enum State {
        case idle
        case running(BookImportProgress)
        case finished(BookImportOutcome)
        case failed(String)
    }

    private(set) var state: State = .idle
    private var task: Task<Void, Never>?

    var isRunning: Bool {
        if case .running = state { return true }
        return false
    }

    /// Starts importing the EPUB at `url`. Ignored while another import runs.
    func start(
        _ url: URL, context: ModelContext, activity: LibraryActivity, storage: BookStorage = BookStorage()
    ) {
        guard !isRunning else { return }
        state = .running(BookImportProgress(message: "Starting", fraction: 0))
        task = activity.run { [weak self] in
            do {
                let outcome = try await BookImportService.importBook(
                    from: url, into: context, storage: storage,
                    progress: { progress in
                        Task { @MainActor in self?.update(progress) }
                    })
                self?.state = .finished(outcome)
            } catch is CancellationError {
                self?.state = .idle
            } catch {
                self?.state = .failed(error.localizedDescription)
            }
            self?.task = nil
        }
    }

    /// Stops the import. Nothing of it is kept: the staging directory is removed and no book is saved.
    func cancel() { task?.cancel() }

    func dismiss() {
        if !isRunning { state = .idle }
    }

    private func update(_ progress: BookImportProgress) {
        if case .running = state { state = .running(progress) }
    }

    /// The files the library takes: EPUB, by the picker or by dropping them.
    nonisolated static func epubs(in urls: [URL]) -> [URL] {
        urls.filter { $0.pathExtension.lowercased() == "epub" }
    }
}

/// What the import is doing, or what it did, above the mini-player.
struct BookImportBanner: View {
    let controller: BookImportController
    @State private var showingReport = false

    var body: some View {
        switch controller.state {
        case .idle:
            EmptyView()
        case .running(let progress):
            HStack(spacing: 12) {
                ProgressView(value: progress.fraction)
                    .frame(maxWidth: 120)
                Text(progress.message)
                    .font(.subheadline)
                Spacer()
                Button("Cancel", role: .cancel) { controller.cancel() }
            }
            .padding(12)
            .background(.bar)
        case .finished(let outcome):
            HStack(spacing: 12) {
                Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                VStack(alignment: .leading) {
                    Text("Imported \(outcome.title)").font(.subheadline.bold())
                    Text(summary(of: outcome)).font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button("Details") { showingReport = true }
                Button("OK") { controller.dismiss() }
            }
            .padding(12)
            .background(.bar)
            .sheet(isPresented: $showingReport) { BookImportReportView(outcome: outcome) }
        case .failed(let message):
            HStack(spacing: 12) {
                Image(systemName: "xmark.octagon.fill").foregroundStyle(.red)
                VStack(alignment: .leading) {
                    Text("The book was not imported").font(.subheadline.bold())
                    Text(message).font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button("OK") { controller.dismiss() }
            }
            .padding(12)
            .background(.bar)
        }
    }

    private func summary(of outcome: BookImportOutcome) -> String {
        let losses = outcome.report.losses.count
        let warnings = outcome.report.warnings.count
        var parts = ["\(outcome.chapterCount) chapters"]
        if losses > 0 { parts.append("\(losses) losses") }
        if warnings > 0 { parts.append("\(warnings) warnings") }
        return parts.joined(separator: ", ")
    }
}

/// The import report: what the book had that the result does not, and what was repaired.
struct BookImportReportView: View {
    let outcome: BookImportOutcome
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                if outcome.filesInStaging {
                    Section {
                        Label(
                            "The book is saved, but its files are not in their final place yet. Koro moves them at the next launch.",
                            systemImage: "exclamationmark.triangle"
                        )
                        .foregroundStyle(.orange)
                    }
                }
                section("Lost", outcome.report.losses)
                section("Repaired", outcome.report.warnings)
                if outcome.report.losses.isEmpty && outcome.report.warnings.isEmpty {
                    Text("Nothing was lost or repaired.").foregroundStyle(.secondary)
                }
            }
            .navigationTitle(outcome.title)
            .inlineTitle()
            .toolbar {
                ToolbarItem(placement: dialogConfirmationPlacement) { Button("Done") { dismiss() } }
            }
            #if os(macOS)
                .frame(minWidth: 460, minHeight: 360)
            #endif
        }
    }

    @ViewBuilder private func section(_ title: String, _ issues: [ImportIssue]) -> some View {
        if !issues.isEmpty {
            Section(title) {
                ForEach(Array(issues.enumerated()), id: \.offset) { _, issue in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(issue.count > 1 ? "\(issue.detail) (×\(issue.count))" : issue.detail)
                        if let path = issue.path {
                            Text(path).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
            }
        }
    }
}
