import Foundation
import SwiftData

/// One change to the library that is stored whole or not at all, files included.
///
/// Until it is stored, the files it replaces stay where the store says they are, and the player is told nothing. The
/// change is made on the main actor without suspending, so nothing else saves the context meanwhile.
public final class LibraryTransaction {
    private var added: [URL] = []
    private var replaced: [URL] = []
    private var changes: [AudioLibrary.Change] = []
    private var following: [() -> Void] = []

    private init() {}

    /// Saves what was pending, runs `change` and saves it. A failure of the first save leaves the context as it is: what
    /// is pending there is not this change's to discard. After that a failure undoes the change and removes its files.
    ///
    /// A rollback of objects that were not loaded traps in SwiftData: `change` loads what a deletion cascades to first.
    /// - Parameter entries: the entries whose audio may be replaced or removed. The player saves its place in them first,
    ///   while the old audio and timings are there: later it would store a part of the change.
    public static func run<T>(
        in context: ModelContext, changingAudioOf entries: some Sequence<UUID> = EmptyCollection<UUID>(),
        save: (ModelContext) throws -> Void = { try $0.save() }, _ change: (LibraryTransaction) throws -> T
    ) throws -> T {
        for id in entries { AudioLibrary.announceWillChange(id) }
        try save(context)

        let transaction = LibraryTransaction()
        let result: T
        do {
            result = try change(transaction)
            try AudioLibrary.storing(transaction.changes.map(\.entryID)) { try save(context) }
        } catch {
            context.rollback()
            remove(transaction.added)
            throw error
        }
        remove(transaction.replaced)
        for work in transaction.following { work() }
        for change in transaction.changes { AudioLibrary.announce(change) }
        return result
    }

    /// `file` was put in the library by this change: removed if the change is not stored.
    public func adds(_ file: URL) { added.append(file) }

    /// The library names `file` no more: removed once the change is stored.
    public func discards(_ file: URL) { replaced.append(file) }

    /// Runs `work` once the change is stored, such as stopping work for an entry that is gone.
    public func afterStoring(_ work: @escaping () -> Void) { following.append(work) }

    /// Told to the player once the change is stored.
    func announces(_ change: AudioLibrary.Change) { changes.append(change) }

    private static func remove(_ files: [URL]) {
        for file in files { try? FileManager.default.removeItem(at: file) }
    }
}
