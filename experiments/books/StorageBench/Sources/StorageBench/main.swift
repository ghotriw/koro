import BookImport
import CryptoKit
import Foundation
import SwiftData

// Usage:
//   StorageBench write  <A|B|C|D> <epub>
//   StorageBench list   <A|B|C> [--partial]
//   StorageBench open   <A|B|C> <chapter index>
//   StorageBench hashes <A|B|C>
//   StorageBench write-synthetic <A|B|C> <count> <bytes>
//   StorageBench disk   <A|B|C>
//   StorageBench sizes  <epub>
// The store lives in $STORAGE_BENCH_DIR/<variant>. Every command is one process.

enum BenchError: Error, CustomStringConvertible {
    case usage(String)
    var description: String {
        switch self {
        case .usage(let message): return message
        }
    }
}

enum Variant: String {
    case a = "A"
    case b = "B"
    case c = "C"
    case d = "D"

    var models: [any PersistentModel.Type] {
        switch self {
        case .a: return [EntryA.self]
        case .b: return [EntryB.self]
        case .c: return [EntryC.self]
        case .d: return [EntryD.self, ChapterContentD.self]
        }
    }
}

struct Payload {
    var title: String
    var data: Data
    var hash: String
    var renderedLength: Int
}

func sha256(_ data: Data) -> String {
    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
}

func baseDirectory() throws -> URL {
    guard let path = ProcessInfo.processInfo.environment["STORAGE_BENCH_DIR"], !path.isEmpty else {
        throw BenchError.usage("set STORAGE_BENCH_DIR to a temporary folder")
    }
    return URL(fileURLWithPath: path, isDirectory: true)
}

func variantDirectory(_ variant: Variant) throws -> URL {
    try baseDirectory().appendingPathComponent(variant.rawValue, isDirectory: true)
}

func makeContainer(_ variant: Variant) throws -> ModelContainer {
    let directory = try variantDirectory(variant)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let schema = Schema(variant.models)
    let configuration = ModelConfiguration(schema: schema, url: directory.appendingPathComponent("store.sqlite"))
    return try ModelContainer(for: schema, configurations: [configuration])
}

func diskSize(of url: URL) -> Int {
    guard let walker = FileManager.default.enumerator(at: url, includingPropertiesForKeys: [.fileSizeKey]) else {
        return 0
    }
    var total = 0
    for case let file as URL in walker {
        total += (try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
    }
    return total
}

func payloads(epub: String) throws -> (payloads: [Payload], importMs: Double) {
    let start = now()
    let result = try EPUBImporter.importBook(at: URL(fileURLWithPath: epub))
    let importMs = Double(now() - start) / 1e6
    var out: [Payload] = []
    for (index, chapter) in result.book.chapters.enumerated() {
        let data = try DocumentCodec.encode(chapter.document)
        let projection = try TextProjection(document: chapter.document)
        out.append(
            Payload(
                title: chapter.title ?? "Chapter \(index + 1)", data: data, hash: sha256(data),
                renderedLength: projection.text.utf16.count))
    }
    return (out, importMs)
}

func median(_ values: [Int]) -> Double {
    let sorted = values.sorted()
    guard !sorted.isEmpty else { return 0 }
    return sorted.count % 2 == 1
        ? Double(sorted[sorted.count / 2])
        : Double(sorted[sorted.count / 2 - 1] + sorted[sorted.count / 2]) / 2
}

// MARK: Commands

func write(_ variant: Variant, epub: String) throws {
    // The import and encoding come first and are not part of the measured scenario.
    let (items, importMs) = try payloads(epub: epub)
    try store(items, in: variant, importMs: importMs)
}

/// Not a book: `count` documents of `bytes` random bytes each, to see how the variants behave with large documents.
/// `open` cannot decode them; `list`, `hashes` and `disk` work.
func writeSynthetic(_ variant: Variant, count: Int, bytes: Int) throws {
    var generator = SystemRandomNumberGenerator()
    let items = (0..<count).map { index in
        let data = Data((0..<bytes).map { _ in UInt8.random(in: 0...255, using: &generator) })
        return Payload(title: "Synthetic \(index)", data: data, hash: sha256(data), renderedLength: bytes / 2)
    }
    try store(items, in: variant, importMs: 0)
}

func store(_ items: [Payload], in variant: Variant, importMs: Double) throws {
    let directory = try variantDirectory(variant)
    try? FileManager.default.removeItem(at: directory)

    var meter = Meter()
    let container = try makeContainer(variant)
    let context = ModelContext(container)
    context.autosaveEnabled = false
    meter.mark("open")
    let documents = directory.appendingPathComponent("docs", isDirectory: true)
    if variant == .c { try FileManager.default.createDirectory(at: documents, withIntermediateDirectories: true) }
    for (index, item) in items.enumerated() {
        let id = UUID()
        switch variant {
        case .a:
            context.insert(
                EntryA(
                    id: id, title: item.title, sortOrder: index, renderedTextLength: item.renderedLength,
                    documentHash: item.hash, document: item.data))
        case .b:
            context.insert(
                EntryB(
                    id: id, title: item.title, sortOrder: index, renderedTextLength: item.renderedLength,
                    documentHash: item.hash, document: item.data))
        case .c:
            let name = "\(id.uuidString).json"
            try item.data.write(to: documents.appendingPathComponent(name), options: .atomic)
            context.insert(
                EntryC(
                    id: id, title: item.title, sortOrder: index, renderedTextLength: item.renderedLength,
                    documentHash: item.hash, documentPath: "docs/\(name)"))
        case .d:
            let entry = EntryD(
                id: id, title: item.title, sortOrder: index, renderedTextLength: item.renderedLength,
                documentHash: item.hash)
            context.insert(entry)
            entry.content = ChapterContentD(document: item.data)
        }
    }
    try context.save()
    meter.report(["cmd": "write", "variant": variant.rawValue, "chapters": "\(items.count)"])

    let sizes = items.map(\.data.count)
    let largest = sizes.indices.max { sizes[$0] < sizes[$1] } ?? 0
    let order = sizes.indices.sorted { sizes[$0] < sizes[$1] }
    let middle = order.isEmpty ? 0 : order[order.count / 2]
    print(
        "INFO variant=\(variant.rawValue) chapters=\(items.count) importMs=\(String(format: "%.1f", importMs)) "
            + "largest=\(largest) median=\(middle) diskBytes=\(diskSize(of: directory))")
}

func list(_ variant: Variant, partial: Bool) throws {
    var meter = Meter()
    let container = try makeContainer(variant)
    let context = ModelContext(container)
    meter.mark("open")
    var count = 0
    var total = 0
    switch variant {
    case .a:
        var descriptor = FetchDescriptor<EntryA>(sortBy: [SortDescriptor(\.sortOrder)])
        if partial { descriptor.propertiesToFetch = [\.id, \.title, \.sortOrder, \.renderedTextLength] }
        for entry in try context.fetch(descriptor) {
            _ = entry.title
            _ = entry.id
            total += entry.renderedTextLength
            count += 1
        }
    case .b:
        var descriptor = FetchDescriptor<EntryB>(sortBy: [SortDescriptor(\.sortOrder)])
        if partial { descriptor.propertiesToFetch = [\.id, \.title, \.sortOrder, \.renderedTextLength] }
        for entry in try context.fetch(descriptor) {
            _ = entry.title
            _ = entry.id
            total += entry.renderedTextLength
            count += 1
        }
    case .c:
        var descriptor = FetchDescriptor<EntryC>(sortBy: [SortDescriptor(\.sortOrder)])
        if partial { descriptor.propertiesToFetch = [\.id, \.title, \.sortOrder, \.renderedTextLength] }
        for entry in try context.fetch(descriptor) {
            _ = entry.title
            _ = entry.id
            total += entry.renderedTextLength
            count += 1
        }
    case .d:
        var descriptor = FetchDescriptor<EntryD>(sortBy: [SortDescriptor(\.sortOrder)])
        if partial { descriptor.propertiesToFetch = [\.id, \.title, \.sortOrder, \.renderedTextLength] }
        for entry in try context.fetch(descriptor) {
            _ = entry.title
            _ = entry.id
            total += entry.renderedTextLength
            count += 1
        }
    }
    meter.report(
        [
            "cmd": partial ? "list-partial" : "list", "variant": variant.rawValue, "rows": "\(count)",
            "chars": "\(total)",
        ])
}

func open(_ variant: Variant, chapter: Int) throws {
    var meter = Meter()
    let container = try makeContainer(variant)
    let context = ModelContext(container)
    meter.mark("open")
    let data: Data
    let expectedHash: String
    switch variant {
    case .a:
        var descriptor = FetchDescriptor<EntryA>(predicate: #Predicate { $0.sortOrder == chapter })
        descriptor.fetchLimit = 1
        guard let entry = try context.fetch(descriptor).first else { throw BenchError.usage("no chapter \(chapter)") }
        data = entry.document
        expectedHash = entry.documentHash
    case .b:
        var descriptor = FetchDescriptor<EntryB>(predicate: #Predicate { $0.sortOrder == chapter })
        descriptor.fetchLimit = 1
        guard let entry = try context.fetch(descriptor).first else { throw BenchError.usage("no chapter \(chapter)") }
        data = entry.document
        expectedHash = entry.documentHash
    case .c:
        var descriptor = FetchDescriptor<EntryC>(predicate: #Predicate { $0.sortOrder == chapter })
        descriptor.fetchLimit = 1
        guard let entry = try context.fetch(descriptor).first else { throw BenchError.usage("no chapter \(chapter)") }
        data = try Data(contentsOf: try variantDirectory(variant).appendingPathComponent(entry.documentPath))
        expectedHash = entry.documentHash
    case .d:
        var descriptor = FetchDescriptor<EntryD>(predicate: #Predicate { $0.sortOrder == chapter })
        descriptor.fetchLimit = 1
        guard let entry = try context.fetch(descriptor).first else { throw BenchError.usage("no chapter \(chapter)") }
        data = entry.content?.document ?? Data()
        expectedHash = entry.documentHash
    }
    meter.mark("load")
    guard sha256(data) == expectedHash else { throw BenchError.usage("hash mismatch in chapter \(chapter)") }
    meter.mark("verify")
    let document = try DocumentCodec.decode(data)
    meter.mark("decode")
    let projection = try TextProjection(document: document)
    meter.mark("project")
    meter.report(
        [
            "cmd": "open", "variant": variant.rawValue, "chapter": "\(chapter)", "bytes": "\(data.count)",
            "chars": "\(projection.text.utf16.count)",
        ])
}

/// Disk use of a variant at rest (after the writing process has exited and the WAL is checkpointed).
func disk(_ variant: Variant) throws {
    let directory = try variantDirectory(variant)
    let sqlite =
        (try? directory.appendingPathComponent("store.sqlite").resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
    var external = 0
    if let walker = FileManager.default.enumerator(
        at: directory.appendingPathComponent(".store_SUPPORT"), includingPropertiesForKeys: [.isRegularFileKey])
    {
        for case let file as URL in walker
        where (try? file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true {
            external += 1
        }
    }
    let documents = directory.appendingPathComponent("docs")
    let files = (try? FileManager.default.contentsOfDirectory(atPath: documents.path).count) ?? 0
    print(
        "DISK variant=\(variant.rawValue) totalBytes=\(diskSize(of: directory)) sqliteBytes=\(sqlite) "
            + "externalFiles=\(external) documentFiles=\(files)")
}

func hashes(_ variant: Variant) throws {
    var meter = Meter()
    let container = try makeContainer(variant)
    let context = ModelContext(container)
    meter.mark("open")
    var all: [String] = []
    switch variant {
    case .a: all = try context.fetch(FetchDescriptor<EntryA>(sortBy: [SortDescriptor(\.sortOrder)])).map(\.documentHash)
    case .b: all = try context.fetch(FetchDescriptor<EntryB>(sortBy: [SortDescriptor(\.sortOrder)])).map(\.documentHash)
    case .c: all = try context.fetch(FetchDescriptor<EntryC>(sortBy: [SortDescriptor(\.sortOrder)])).map(\.documentHash)
    case .d: all = try context.fetch(FetchDescriptor<EntryD>(sortBy: [SortDescriptor(\.sortOrder)])).map(\.documentHash)
    }
    let digest = sha256(Data(all.joined().utf8))
    meter.report([
        "cmd": "hashes", "variant": variant.rawValue, "rows": "\(all.count)", "digest": String(digest.prefix(12)),
    ])
}

func sizes(epub: String) throws {
    let (items, _) = try payloads(epub: epub)
    let json = items.map(\.data.count)
    let packed = try items.map { try ($0.data as NSData).compressed(using: .lzfse).length }
    func line(_ name: String, _ values: [Int]) {
        print(
            "SIZES \(name) chapters=\(values.count) median=\(Int(median(values))) max=\(values.max() ?? 0) "
                + "sum=\(values.reduce(0, +))")
    }
    line("json", json)
    line("lzfse", packed)
}

// MARK: Entry point

do {
    let arguments = Array(CommandLine.arguments.dropFirst())
    guard let command = arguments.first else { throw BenchError.usage("commands: write list open hashes sizes") }
    if command == "sizes" {
        guard arguments.count == 2 else { throw BenchError.usage("sizes <epub>") }
        try sizes(epub: arguments[1])
    } else {
        guard arguments.count >= 2, let variant = Variant(rawValue: arguments[1].uppercased()) else {
            throw BenchError.usage("\(command) <A|B|C> ...")
        }
        switch command {
        case "write":
            guard arguments.count == 3 else { throw BenchError.usage("write <variant> <epub>") }
            try write(variant, epub: arguments[2])
        case "write-synthetic":
            guard arguments.count == 4, let count = Int(arguments[2]), let bytes = Int(arguments[3]) else {
                throw BenchError.usage("write-synthetic <variant> <count> <bytes>")
            }
            try writeSynthetic(variant, count: count, bytes: bytes)
        case "list": try list(variant, partial: arguments.contains("--partial"))
        case "open":
            guard arguments.count == 3, let chapter = Int(arguments[2]) else {
                throw BenchError.usage("open <variant> <chapter index>")
            }
            try open(variant, chapter: chapter)
        case "hashes": try hashes(variant)
        case "disk": try disk(variant)
        default: throw BenchError.usage("unknown command \(command)")
        }
    }
} catch {
    FileHandle.standardError.write(Data("error: \(error)\n".utf8))
    exit(1)
}
