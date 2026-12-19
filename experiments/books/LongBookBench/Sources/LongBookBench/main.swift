import BookImport
import Darwin
import Foundation
import SpeechAlignmentCore
import SwiftData

// Usage (every command is one process; the library lives in $LONGBOOK_BENCH_DIR):
//   LongBookBench import <epub>             fresh library, the app's importer; prints RESULT
//   LongBookBench prepare                   adds a reading place and word timings to chosen chapters (not measured)
//   LongBookBench library                   what the library screen reads for its folder list
//   LongBookBench book                      what the book screen reads: contents, progress, Resume
//   LongBookBench chapter <plain|timed> <median|largest>
//   LongBookBench booktext                  the whole book's text for the continuous reader
//   LongBookBench readerkey                 what the continuous reader's body computes on every evaluation
//   LongBookBench manifest                  the sync manifest with no changes: build, encode, decode, merge
//   LongBookBench hashes                    hashing the book's files as a receiver does
// RESULT lines go to stderr, so a `-com.apple.CoreData.SQLDebug 1` log on stderr can be read next to them.

// MARK: - Measuring

/// `phys_footprint` and its lifetime peak, in bytes.
nonisolated func footprint() -> (current: UInt64, peak: UInt64) {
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

nonisolated func now() -> UInt64 { clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW) }

/// Wall time and growth of `phys_footprint` from the start of the scenario (the baseline is taken before the store
/// opens, so opening the container counts); `mark` records cumulative times, printed as steps.
struct Meter {
    let startTime = now()
    let start = footprint()
    var marks: [(String, Double)] = []
    var extra: [String: String] = [:]

    mutating func mark(_ name: String) { marks.append((name, Double(now() - startTime) / 1e6)) }

    func report(_ scenario: String) {
        let end = footprint()
        let ms = Double(now() - startTime) / 1e6
        let grow = (Double(end.current) - Double(start.current)) / 1_048_576
        let peak = (Double(end.peak) - Double(start.current)) / 1_048_576
        var line = "RESULT scenario=\(scenario)"
        for key in extra.keys.sorted() { line += " \(key)=\(extra[key]!)" }
        line += String(format: " ms=%.2f footprintMB=%.2f peakMB=%.2f", ms, grow, peak)
        var previous = 0.0
        for (name, value) in marks {
            line += String(format: " %@Ms=%.2f", name, value - previous)
            previous = value
        }
        FileHandle.standardError.write(Data((line + "\n").utf8))
    }
}

// MARK: - Library

struct Bench {
    let directory: URL
    let store: LibraryStore
    let storage: BookStorage

    init() throws {
        guard let path = ProcessInfo.processInfo.environment["LONGBOOK_BENCH_DIR"], !path.isEmpty else {
            throw BenchError("set LONGBOOK_BENCH_DIR to a temporary folder")
        }
        directory = URL(fileURLWithPath: path, isDirectory: true)
        let books = directory.appending(path: "Books", directoryHint: .isDirectory)
        store = LibraryStore(
            url: directory.appending(path: "store.sqlite"), files: LibraryFiles(documents: directory, books: books))
        storage = BookStorage(root: books)
    }

    func open() throws -> ModelContainer { try store.open() }
}

struct BenchError: Error, CustomStringConvertible {
    var description: String
    init(_ description: String) { self.description = description }
}

/// The chapters of the book by rendered length, ascending, the primary ones only.
func chaptersByLength(_ folder: Folder) -> [Entry] {
    folder.entries.filter(\.isPrimary).sorted { ($0.renderedTextLength ?? 0) < ($1.renderedTextLength ?? 0) }
}

/// Which chapters `prepare` gave timings to, and which stay plain. A plain and a timed one of nearly equal length,
/// at the median and at the longest end.
struct Picks {
    var plainMedian: Entry
    var timedMedian: Entry
    var plainLargest: Entry
    var timedLargest: Entry

    init(_ folder: Folder) throws {
        let sorted = chaptersByLength(folder)
        guard sorted.count >= 8 else { throw BenchError("too few chapters") }
        let mid = sorted.count / 2
        plainMedian = sorted[mid]
        timedMedian = sorted[mid + 1]
        plainLargest = sorted[sorted.count - 1]
        timedLargest = sorted[sorted.count - 2]
    }
}

func theBook(_ context: ModelContext) throws -> Folder {
    let folders = try context.fetch(FetchDescriptor<Folder>())
    guard let folder = folders.first(where: { $0.kind == .book }) else { throw BenchError("no book in the library") }
    return folder
}

// MARK: - Scenarios

func runImport(_ path: String) async throws {
    let bench = try Bench()
    try? FileManager.default.removeItem(at: bench.directory)
    try FileManager.default.createDirectory(at: bench.directory, withIntermediateDirectories: true)
    var meter = Meter()
    let container = try bench.open()
    meter.mark("openStore")
    // The step the progress message names marks the end of the previous one.
    let phases = PhaseLog(meter: meter)
    let outcome = try await BookImportService.importBook(
        from: URL(fileURLWithPath: path), into: container.mainContext, storage: bench.storage,
        progress: { phases.note($0.message) })
    meter.mark("import")
    meter.extra["chapters"] = String(outcome.chapterCount)
    meter.extra["inStaging"] = String(outcome.filesInStaging)
    for (name, ms) in phases.snapshot() {
        meter.extra["at_" + name.replacingOccurrences(of: " ", with: "_")] = String(format: "%.1f", ms)
    }
    meter.report("import")
    // The import saved a cover into the real Documents/Covers; the bench removes it.
    let context = ModelContext(container)
    if let folder = try context.fetch(FetchDescriptor<Folder>()).first {
        let cover = folder.coverImageName
        CoverImageManager.shared.deleteImage(named: cover)
        folder.coverImageName = nil
        folder.coverHash = nil
        try context.save()
    }
}

/// Time of the first message of each phase of an import, to see where it goes.
nonisolated final class PhaseLog: @unchecked Sendable {
    private let lock = NSLock()
    private let start = now()
    private var seen: [(String, Double)] = []
    init(meter: Meter) {}

    func note(_ message: String) {
        lock.lock()
        defer { lock.unlock() }
        if !seen.contains(where: { $0.0 == message }) { seen.append((message, Double(now() - start) / 1e6)) }
    }

    func snapshot() -> [(String, Double)] {
        lock.lock()
        defer { lock.unlock() }
        return seen
    }
}

/// Adds what the scenarios need and a fresh book does not have: a reading place two thirds in, and word timings
/// for the "timed" chapters (a word every 0.3 s over the chapter's own projection).
func runPrepare() throws {
    let bench = try Bench()
    let container = try bench.open()
    let context = container.mainContext
    let folder = try theBook(context)
    let picks = try Picks(folder)
    for entry in [picks.timedMedian, picks.timedLargest] {
        let projection = entry.projection
        var tokens: [WordToken] = []
        let text = projection.text as NSString
        var time = 0.0
        text.enumerateSubstrings(in: NSRange(location: 0, length: text.length), options: .byWords) {
            word, range, _, _ in
            guard let word else { return }
            tokens.append(WordToken(word: word, nsRange: range, startTime: time, endTime: time + 0.3))
            time += 0.3
        }
        entry.audioHash = "bench-audio-" + entry.id.uuidString
        entry.setTimings(
            try JSONEncoder().encode(tokens), projectionVersion: TextProjection.version,
            textHash: projection.textHash, audioHash: entry.audioHash)
        print(
            "timings for chapter of \(projection.text.utf16.count) characters: \(tokens.count) words, \(entry.tokens?.count ?? 0) bytes"
        )
    }
    let ids = [picks.plainMedian, picks.timedMedian, picks.plainLargest, picks.timedLargest].map { $0.id.uuidString }
    try JSONEncoder().encode(ids).write(to: bench.directory.appending(path: "picks.json"))
    let order = folder.primaryChapters
    let place = order[order.count * 2 / 3]
    folder.setReadingPlace(chapter: place, offset: (place.renderedTextLength ?? 0) / 2)
    for entry in order.prefix(order.count / 2) { entry.markFinished() }
    try context.save()
}

func runLibrary() throws {
    let bench = try Bench()
    var meter = Meter()
    let container = try bench.open()
    meter.mark("openStore")
    let context = container.mainContext
    // What `LibraryView` reads: the folders, then per folder the name, the cover and the number of entries.
    let folders = try context.fetch(FetchDescriptor<Folder>())
    meter.mark("fetchFolders")
    var checksum = 0
    for folder in folders {
        checksum &+= folder.name.count + (folder.coverImageName?.count ?? 0) + folder.iconName.count
        checksum &+= folder.entries.count
    }
    meter.mark("rows")
    meter.extra["folders"] = String(folders.count)
    meter.extra["check"] = String(checksum)
    meter.report("library")
}

func runBook() throws {
    let bench = try Bench()
    var meter = Meter()
    let container = try bench.open()
    meter.mark("openStore")
    let context = container.mainContext
    let folder = try theBook(context)
    meter.mark("fetchFolder")
    // One evaluation of the book screen's body (`FolderView.bookView`), step by step, as the screen does it now:
    // the chapters sorted once, an ID dictionary for the rows, the contents tree, the header.
    let entries = folder.entries
    meter.mark("entries")
    let chapters = folder.primaryChapters
    meter.mark("sortChapters")
    let byID = Dictionary(entries.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    meter.mark("idDictionary")
    let items = BookContents.items(in: folder.bookManifest)
    meter.mark("decodeContents")
    let nodes = BookContents.nodes(items, chapters: Set(byID.keys))
    meter.mark("contentsTree")
    let rows = nodes.map { flatten($0) } ?? []
    meter.mark("flatten")
    var finished = 0
    for row in rows {
        if let id = row.entryID, let entry = byID[id], entry.finishedAt != nil { finished += 1 }
    }
    meter.mark("rowLookups")
    let progress = folder.bookProgress(in: chapters)
    meter.mark("progress")
    let resume = folder.resumeEntry(primaryChapters: chapters)
    meter.mark("resume")
    meter.extra["chapters"] = String(entries.count)
    meter.extra["rows"] = String(rows.count)
    meter.extra["finished"] = String(finished)
    meter.extra["progress"] = String(format: "%.3f", progress)
    meter.extra["resume"] = String((resume?.title ?? "").prefix(20)).replacingOccurrences(of: " ", with: "_")
    meter.report("book")
}

func flatten(_ node: ContentsNode) -> [ContentsNode] { [node] + node.children.flatMap(flatten) }
func flatten(_ nodes: [ContentsNode]) -> [ContentsNode] { nodes.flatMap(flatten) }

func runChapter(timed: Bool, largest: Bool) throws {
    let bench = try Bench()
    // Which chapter is chosen by `prepare`, outside the measurement.
    let ids = try JSONDecoder().decode(
        [String].self, from: Data(contentsOf: bench.directory.appending(path: "picks.json")))
    let slot = (largest ? 2 : 0) + (timed ? 1 : 0)
    guard let id = UUID(uuidString: ids[slot]) else { throw BenchError("bad picks") }
    var meter = Meter()
    let container = try bench.open()
    meter.mark("openStore")
    let context = container.mainContext
    // The reader fetches the chapter by ID.
    var descriptor = FetchDescriptor<Entry>(predicate: #Predicate { $0.id == id })
    descriptor.fetchLimit = 1
    guard let entry = try context.fetch(descriptor).first else { throw BenchError("chapter missing") }
    meter.mark("fetchEntry")
    let document = try entry.chapterDocument()  // loads the content row, checks the hash, decodes
    meter.mark("loadAndDecode")
    let projection = entry.projection
    meter.mark("project")
    var words = 0
    if timed {
        words = entry.words.count  // the JSON decode of the timings, as playback and the reader do
        meter.mark("decodeTimings")
    }
    let placements = document.imagePlacements(in: projection)
    let styles = ReaderBlockStyle.make(document: document, projection: projection)
    meter.mark("readerLayoutInputs")
    meter.extra["variant"] = (timed ? "timed" : "plain") + "-" + (largest ? "largest" : "median")
    meter.extra["characters"] = String(projection.text.utf16.count)
    meter.extra["documentBytes"] = String(entry.content?.document?.count ?? 0)
    meter.extra["timingBytes"] = String(entry.content?.tokens?.count ?? 0)
    meter.extra["words"] = String(words)
    meter.extra["extras"] = String(placements.count + styles.count)
    meter.report("chapter")
}

func runBookText() async throws {
    let bench = try Bench()
    var meter = Meter()
    let container = try bench.open()
    meter.mark("openStore")
    let context = container.mainContext
    let folder = try theBook(context)
    meter.mark("fetchFolder")
    let text = try await BookTextBuilder.bookText(for: folder, cache: BookTextCache())
    meter.mark("bookText")
    meter.extra["characters"] = String(text.projection.text.utf16.count)
    meter.extra["segments"] = String(text.map.segments.count)
    meter.report("booktext")
}

func runReaderKey() throws {
    let bench = try Bench()
    var meter = Meter()
    let container = try bench.open()
    meter.mark("openStore")
    let folder = try theBook(container.mainContext)
    meter.mark("fetchFolder")
    _ = folder.entries
    meter.mark("entries")
    // `BookReaderView.body`: `.task(id: key(for: folder, chapters: readingOrder(of: folder)))`, and `neighbour` and
    // `init` call `readingOrder` as well.
    let order = BookTextBuilder.readingOrder(of: folder)
    meter.mark("readingOrder")
    let key = BookTextBuilder.key(for: folder, chapters: order)
    meter.mark("key")
    let hashed = key.hashValue
    meter.mark("hashKey")
    meter.extra["chapters"] = String(order.count)
    meter.extra["h"] = String(hashed % 10)
    meter.report("readerkey")
}

func runManifest() async throws {
    let bench = try Bench()
    var meter = Meter()
    let container = try bench.open()
    meter.mark("openStore")
    let context = container.mainContext
    guard let manifest = SyncManifest.build(from: context) else { throw BenchError("manifest failed") }
    meter.mark("build")
    let hello = HelloPayload(
        peerUUID: UUID(), displayName: "bench", manifest: manifest, supportsUnavailable: true,
        protocolVersion: FormatVersions.syncProtocol, documentSchemaVersion: FormatVersions.documentSchema,
        projectionVersion: FormatVersions.projection)
    let data = try JSONEncoder().encode(hello)
    meter.mark("encode")
    let decoded = try JSONDecoder().decode(HelloPayload.self, from: data)
    meter.mark("decode")
    // The peer's side of a sync with nothing to change: the real merge against a library equal to the manifest.
    SyncEngine.merge(
        remote: decoded.manifest, remotePeerUUID: UUID(), context: context, manager: P2PManager.shared)
    meter.mark("merge")
    // `syncLog` hops to the main actor for every line; let those finish and count them.
    // Every line is a task that formats a time stamp, prints and appends to the log the Sync screen shows.
    var yields = 0
    var last = -1
    var stable = 0
    while stable < 50 {
        await Task.yield()
        yields += 1
        let count = SyncLogger.shared.logs.count
        stable = count == last ? stable + 1 : 0
        last = count
    }
    meter.mark("logLines")
    let logged = SyncLogger.shared.logs.count
    meter.extra["bytes"] = String(data.count)
    meter.extra["entries"] = String(manifest.entries.count)
    meter.extra["logLines"] = String(logged)
    meter.report("manifest")
}

func runHashes() throws {
    let bench = try Bench()
    let container = try bench.open()
    let context = container.mainContext
    let folder = try theBook(context)
    // The documents as a receiver gets them: files in a temporary folder, written before the clock starts.
    let received = bench.directory.appending(path: "Received", directoryHint: .isDirectory)
    try? FileManager.default.removeItem(at: received)
    try FileManager.default.createDirectory(at: received, withIntermediateDirectories: true)
    var files: [(URL, String)] = []
    for entry in folder.entries {
        guard let data = entry.content?.document, let hash = entry.documentHash else { continue }
        let url = received.appending(path: entry.id.uuidString)
        try data.write(to: url)
        files.append((url, hash))
    }
    let resourceDirectory = bench.storage.directory(of: folder.id)
    let resources =
        ((try? FileManager.default.contentsOfDirectory(at: resourceDirectory, includingPropertiesForKeys: nil)) ?? [])
        .filter { $0.lastPathComponent != BookImportService.sourceFileName }
    let resourceFiles = resources.map { ($0, $0.lastPathComponent) }
    var meter = Meter()
    var mismatches = 0
    var slowest = 0.0
    for (url, hash) in files {
        let t = now()
        if (try? FileHashing.sha256(url: url)) != hash { mismatches += 1 }
        slowest = max(slowest, Double(now() - t) / 1e6)
    }
    meter.mark("documents")
    for (url, hash) in resourceFiles where (try? FileHashing.sha256(url: url)) != hash { mismatches += 1 }
    meter.mark("resources")
    meter.extra["documents"] = String(files.count)
    meter.extra["resources"] = String(resourceFiles.count)
    meter.extra["documentBytes"] = String(
        try files.reduce(0) { $0 + (try FileManager.default.attributesOfItem(atPath: $1.0.path)[.size] as? Int ?? 0) })
    meter.extra["resourceBytes"] = String(
        try resourceFiles.reduce(0) {
            $0 + (try FileManager.default.attributesOfItem(atPath: $1.0.path)[.size] as? Int ?? 0)
        })
    meter.extra["slowestDocumentMs"] = String(format: "%.2f", slowest)
    meter.extra["mismatches"] = String(mismatches)
    meter.report("hashes")
    try? FileManager.default.removeItem(at: received)
}

// MARK: - Entry point

do {
    let args = Array(CommandLine.arguments.dropFirst())
    switch args.first {
    case "import" where args.count == 2: try await runImport(args[1])
    case "prepare": try runPrepare()
    case "library": try runLibrary()
    case "book": try runBook()
    case "chapter" where args.count == 3:
        try runChapter(timed: args[1] == "timed", largest: args[2] == "largest")
    case "booktext": try await runBookText()
    case "readerkey": try runReaderKey()
    case "manifest": try await runManifest()
    case "hashes": try runHashes()
    default: throw BenchError("see the usage at the top of main.swift")
    }
} catch {
    FileHandle.standardError.write(Data("error: \(error)\n".utf8))
    exit(1)
}
