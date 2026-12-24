import Darwin
import Foundation
import OSLog

/// Timings for the long-book check (docs/books-library.md, Phase 3 step 6): signpost intervals for Instruments and a
/// line in the log for each, so the numbers can be read from Console.app or `log collect` without Instruments.
/// One subsystem and one category: filter on `subsystem == "com.koro.books" && category == "books-perf"`.
///
/// Nothing here changes what the app does or loads: details are autoclosures that read only what is in memory, a
/// signpost costs next to nothing while no tool records, and a line costs a few microseconds. Intervals that repeat
/// are summed (`accumulate`) and written once. Phase 4 reuses this for the queue and generation.
public nonisolated enum BooksPerf {
    public static let subsystem = "com.koro.books"
    public static let category = "books-perf"
    static let signposter = OSSignposter(subsystem: subsystem, category: category)
    public static let logger = Logger(subsystem: subsystem, category: category)

    /// An interval in progress. `end` writes its duration to the log and closes the signpost.
    public struct Interval: Sendable {
        public let name: StaticString
        fileprivate let state: OSSignpostIntervalState
        fileprivate let start: UInt64

        public func end(_ detail: @autoclosure () -> String = "") {
            let ms = Double(clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW) - start) / 1e6
            signposter.endInterval(name, state)
            let detail = detail()
            logger.notice(
                "\(name.description, privacy: .public): \(ms, format: .fixed(precision: 1), privacy: .public) ms \(detail, privacy: .public)"
            )
        }
    }

    public static func begin(_ name: StaticString) -> Interval {
        Interval(
            name: name, state: signposter.beginInterval(name, id: signposter.makeSignpostID()),
            start: clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW))
    }

    /// One line, for what has no duration.
    public static func note(_ message: String) {
        logger.notice("\(message, privacy: .public)")
    }

    /// Runs `body` as an interval. With `log: false` only the signpost is written: for code that runs on every
    /// evaluation of a view's body, where a line each time would be noise. `detail` is read only when a line is written.
    public static func measure<T>(
        _ name: StaticString, log: Bool = true, detail: @autoclosure () -> String = "", _ body: () throws -> T
    ) rethrows -> T {
        let interval = begin(name)
        defer {
            if log { interval.end(detail()) } else { signposter.endInterval(name, interval.state) }
        }
        return try body()
    }

    // MARK: Intervals that span views

    /// Opened where a screen starts to be built and closed when it is on screen, by name: the views cannot hand the
    /// interval to each other. The latest `open` of a name replaces an earlier one.
    @MainActor private static var pending: [String: Interval] = [:]

    /// Starts `name` unless it is already open (a view's body, and its init, may run many times before the screen
    /// appears). Returns whether this call started it, so the first evaluation can log what later ones only signpost.
    @MainActor
    @discardableResult
    public static func openOnce(_ name: StaticString) -> Bool {
        guard pending["\(name)"] == nil else { return false }
        pending["\(name)"] = begin(name)
        return true
    }

    /// Starts `name`, replacing an open one: for a place that runs once per launch of what it measures.
    @MainActor
    public static func open(_ name: StaticString) {
        pending["\(name)"] = begin(name)
    }

    /// Closes `name` after the view has had two turns of the main run loop to lay out its first frame, which makes
    /// the interval a close upper bound of "tap to content on screen". Does nothing when it is not open.
    @MainActor
    public static func close(_ name: StaticString, _ detail: @autoclosure @escaping @MainActor () -> String = "") {
        guard let interval = pending.removeValue(forKey: "\(name)") else { return }
        DispatchQueue.main.async {
            DispatchQueue.main.async { MainActor.assumeIsolated { interval.end(detail()) } }
        }
    }

    // MARK: Memory

    /// `phys_footprint` and its peak since launch, in megabytes: the number Xcode's memory gauge and the jetsam limit
    /// use.
    public static func memory(_ label: String) {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return }
        let current = Double(info.phys_footprint) / 1_048_576
        let peak = Double(info.ledger_phys_footprint_peak) / 1_048_576
        logger.notice(
            "memory \(label, privacy: .public): footprint \(current, format: .fixed(precision: 1), privacy: .public) MB, peak since launch \(peak, format: .fixed(precision: 1), privacy: .public) MB"
        )
    }
}
