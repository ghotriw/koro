import Combine
import Foundation

/// What a sync log line reports. The log view shows each kind as an SF Symbol.
public nonisolated enum SyncLogKind: String, CaseIterable, Sendable {
    case started, stopped, waiting, warning, error, rejected, manifest, merge, summary, finished, completed
    case folder, entry, note, deleted, tombstone, skipped, position, received, audioDropped

    public var symbolName: String {
        switch self {
        case .started: "play.circle.fill"
        case .stopped: "stop.circle.fill"
        case .waiting: "hourglass"
        case .warning: "exclamationmark.triangle.fill"
        case .error: "xmark.octagon.fill"
        case .rejected: "nosign"
        case .manifest: "shippingbox.fill"
        case .merge: "arrow.triangle.merge"
        case .summary: "list.bullet.clipboard"
        case .finished: "flag.checkered"
        case .completed: "checkmark.circle.fill"
        case .folder: "folder.fill"
        case .entry: "doc.fill"
        case .note: "note.text"
        case .deleted: "trash.fill"
        case .tombstone: "archivebox.fill"
        case .skipped: "forward.end.fill"
        case .position: "bookmark.fill"
        case .received: "arrow.down.circle.fill"
        case .audioDropped: "speaker.slash.fill"
        }
    }
}

public struct SyncLogEntry: Identifiable {
    public let id = UUID()
    public let timestamp: String
    public let kind: SyncLogKind
    public let message: String

    /// Plain-text form for the console and the clipboard.
    var line: String { "[\(timestamp)] [\(kind.rawValue)] \(message)" }
}

@MainActor
public final class SyncLogger: ObservableObject {
    public static let shared = SyncLogger()
    @Published public var logs: [SyncLogEntry] = []

    public var text: String { logs.map(\.line).joined(separator: "\n") }

    /// Syncs run on their own all day: only the last lines are kept.
    private static let limit = 2_000
    private let formatter = DateFormatter()

    private init() { formatter.dateFormat = "HH:mm:ss.SSS" }

    func log(_ kind: SyncLogKind, _ message: String) {
        let entry = SyncLogEntry(timestamp: formatter.string(from: Date()), kind: kind, message: message)
        print(entry.line)
        logs.append(entry)
        if logs.count > Self.limit { logs.removeFirst(Self.limit / 4) }
    }

    public func clear() {
        logs.removeAll()
    }
}

nonisolated func syncLog(_ kind: SyncLogKind, _ message: String) {
    Task { @MainActor in
        SyncLogger.shared.log(kind, message)
    }
}
