import BookImport
import KoroLibrary
import SwiftData
import SwiftUI
import UniformTypeIdentifiers

/// Imports books one after another, for the banner that shows it. A file that comes meanwhile waits for its turn.
@MainActor
@Observable
final class BookImportController {
    /// What became of one file.
    struct Ended: Identifiable {
        struct Failure: Error { let message: String }

        let id = UUID()
        let fileName: String
        let result: Result<BookImportOutcome, Failure>
    }

    enum State {
        case idle
        case running(BookImportProgress)
        /// Every file since the import started, in their order.
        case ended([Ended])
    }

    private(set) var state: State = .idle
    /// The files that ended since the import started, and those still to come after the one that runs.
    private var ended: [Ended] = []
    private var waiting: [URL] = []
    private var task: Task<Void, Never>?
    private var isCancelledByUser = false

    var isRunning: Bool {
        if case .running = state { return true }
        return false
    }

    /// The running file's number and how many there are. Nil when there is only one.
    var place: (number: Int, total: Int)? {
        let total = ended.count + 1 + waiting.count
        return isRunning && total > 1 ? (ended.count + 1, total) : nil
    }

    /// Imports the EPUB files at `urls`, after those that run or wait already.
    func start(
        _ urls: [URL], context: ModelContext, activity: LibraryActivity, storage: BookStorage = BookStorage()
    ) {
        waiting += urls
        guard !isRunning, !waiting.isEmpty else { return }
        ended = []
        importWaiting(into: context, activity: activity, storage: storage)
    }

    private func importWaiting(into context: ModelContext, activity: LibraryActivity, storage: BookStorage) {
        var next: URL? = waiting.removeFirst()
        isCancelledByUser = false
        state = .running(Self.starting)
        task = activity.run {
            while let url = next {
                do {
                    let outcome = try await BookImportService.importBook(
                        from: url, into: context, storage: storage,
                        progress: { progress in
                            Task { @MainActor in self.update(progress) }
                        })
                    self.ended.append(Ended(fileName: url.lastPathComponent, result: .success(outcome)))
                } catch is CancellationError {
                    // The loop ends too.
                } catch {
                    let failure = Ended.Failure(message: error.localizedDescription)
                    self.ended.append(Ended(fileName: url.lastPathComponent, result: .failure(failure)))
                }
                OpenedFile.discard(url)
                guard !Task.isCancelled, !self.waiting.isEmpty else { break }
                next = self.waiting.removeFirst()
                self.state = .running(Self.starting)
            }
            self.task = nil
            // Files that came after the user cancelled. When the library is erased, they are dropped too.
            if self.isCancelledByUser, !self.waiting.isEmpty {
                self.importWaiting(into: context, activity: activity, storage: storage)
                return
            }
            self.dropWaiting()
            self.state = self.ended.isEmpty ? .idle : .ended(self.ended)
        }
    }

    private static let starting = BookImportProgress(message: "Starting", fraction: 0)

    /// Stops the import, also of the files that wait. Nothing of the running one is kept: the staging directory is removed
    /// and no book is saved. Books imported before it stay, and a file that comes later is imported.
    func cancel() {
        guard isRunning else { return }
        dropWaiting()
        isCancelledByUser = true
        task?.cancel()
    }

    private func dropWaiting() {
        for url in waiting { OpenedFile.discard(url) }
        waiting = []
    }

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

/// What the import is doing, or what it did, under every screen.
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
                Text(
                    controller.place.map { "Book \($0.number) of \($0.total): \(progress.message)" } ?? progress.message
                )
                .font(.subheadline)
                Spacer()
                Button("Cancel", role: .cancel) { controller.cancel() }
            }
            .padding(12)
            .background(.bar)
        case .ended(let ended):
            let imported = ended.compactMap { try? $0.result.get() }
            HStack(spacing: 12) {
                if imported.count == ended.count {
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                } else {
                    Image(systemName: "xmark.octagon.fill").foregroundStyle(.red)
                }
                VStack(alignment: .leading) {
                    if ended.count > 1 {
                        Text("Imported \(imported.count) of \(ended.count) books").font(.subheadline.bold())
                    } else if let outcome = imported.first {
                        Text("Imported \(outcome.title)").font(.subheadline.bold())
                        Text(summary(of: outcome)).font(.caption).foregroundStyle(.secondary)
                    } else if case .failure(let failure)? = ended.first?.result {
                        Text("The book was not imported").font(.subheadline.bold())
                        Text(failure.message).font(.caption).foregroundStyle(.secondary)
                    }
                }
                Spacer()
                if ended.count > 1 || !imported.isEmpty {
                    Button("Details") { showingReport = true }
                }
                Button("OK") { controller.dismiss() }
            }
            .padding(12)
            .background(.bar)
            .sheet(isPresented: $showingReport) { BookImportReportView(ended: ended) }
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

/// The import report: what each book had that the result does not, and what was repaired; and why a file is no book here.
struct BookImportReportView: View {
    let ended: [BookImportController.Ended]
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                ForEach(ended) { file in
                    switch file.result {
                    case .success(let outcome): report(outcome)
                    case .failure(let failure):
                        Section(file.fileName) {
                            Label("Not imported. \(failure.message)", systemImage: "xmark.octagon")
                                .foregroundStyle(.red)
                        }
                    }
                }
            }
            .navigationTitle(title)
            .inlineTitle()
            .toolbar {
                ToolbarItem(placement: dialogConfirmationPlacement) { Button("Done") { dismiss() } }
            }
            #if os(macOS)
                .frame(minWidth: 460, minHeight: 360)
            #endif
        }
    }

    private var title: String {
        if ended.count == 1, case .success(let outcome)? = ended.first?.result { return outcome.title }
        return "Imported Books"
    }

    @ViewBuilder private func report(_ outcome: BookImportOutcome) -> some View {
        if ended.count > 1 {
            Section {
                Text(outcome.title).font(.headline)
            }
        }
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
