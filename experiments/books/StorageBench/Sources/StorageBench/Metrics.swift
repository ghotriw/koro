import Darwin
import Foundation

/// `phys_footprint` and its lifetime peak from `task_info(TASK_VM_INFO)`, in bytes.
func footprint() -> (current: UInt64, peak: UInt64) {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
    let result = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
            task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
        }
    }
    guard result == KERN_SUCCESS else { return (0, 0) }
    return (info.phys_footprint, UInt64(info.ledger_phys_footprint_peak))
}

func now() -> UInt64 { clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW) }

/// Measures a scenario: wall time and the growth of `phys_footprint` from the start of the scenario.
/// The baseline is taken before the store is opened, so opening the container counts.
struct Meter {
    let startTime = now()
    let start = footprint()
    var marks: [(String, Double)] = []

    mutating func mark(_ name: String) { marks.append((name, Double(now() - startTime) / 1e6)) }

    func report(_ fields: [String: String]) {
        let end = footprint()
        let ms = Double(now() - startTime) / 1e6
        let grow = (Double(end.current) - Double(start.current)) / 1_048_576
        let peak = (Double(end.peak) - Double(start.current)) / 1_048_576
        var line = "RESULT"
        for key in fields.keys.sorted() { line += " \(key)=\(fields[key]!)" }
        line += String(format: " ms=%.2f footprintMB=%.2f peakMB=%.2f", ms, grow, peak)
        for (name, value) in marks { line += String(format: " %@Ms=%.2f", name, value) }
        print(line)
    }
}
