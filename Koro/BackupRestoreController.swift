import KoroLibrary
import SwiftData
import SwiftUI

/// The one restore that can run at a time. It goes on when the settings that started it are closed, so its state is not
/// theirs: two at once would share the staging folders of their books.
@MainActor
@Observable
final class BackupRestoreController {
    private(set) var isRunning = false
    /// Why the last one failed, until the user has read it.
    var error: String?

    /// Restores the backup at `url`. Ignored while another restore runs.
    /// - Parameter activity: erasing the library stops the restore and waits for its end.
    func start(_ url: URL, context: ModelContext, activity: LibraryActivity, books: BookStorage = BookStorage()) {
        guard !isRunning else { return }
        isRunning = true
        error = nil
        activity.run {
            defer { OpenedFile.discard(url) }
            do {
                try await BackupManager.shared.restoreBackup(from: url, modelContext: context, books: books)
            } catch {
                self.error = error.localizedDescription
            }
            self.isRunning = false
        }
    }
}
