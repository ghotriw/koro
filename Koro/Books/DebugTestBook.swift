#if DEBUG
    import AVFoundation
    import BookImport
    import Foundation
    import SwiftData

    /// The test book with audio of `DebugFixtures/TestBook/`: a small EPUB with four chapters and a short audio file
    /// for three of them. It lets book playback be checked without speech generation. Audio goes in through
    /// `AudioLibrary.install`, the path generation and sync use. Word timings are not stored with the fixture: they
    /// are built here from the chapter's current projection, spread evenly over the audio, so they always match
    /// the text identity and the audio hash. Highlighting is only approximate; the fixture exists to check the
    /// moves between chapters. Compiled in Debug only.
    enum DebugTestBook {
        /// The fixture's chapters in book order. `audio` is the file that says the chapter's text.
        static let chapters: [(title: String, audio: String, isPrimary: Bool)] = [
            ("The First Chapter", "one.m4a", true),
            ("A Side Note", "", false),
            ("The Second Chapter", "two.m4a", true),
            ("The Third Chapter", "three.m4a", true),
        ]

        enum Failure: Error, LocalizedError {
            case missingFixture(URL)
            case notImported
            var errorDescription: String? {
                switch self {
                case .missingFixture(let url): "The test book is missing: \(url.path)"
                case .notImported: "Import the test book first."
                }
            }
        }

        /// Where the Debug build keeps the fixture: copied into the bundle by the "Copy debug fixtures" build phase.
        static var bundledDirectory: URL {
            (Bundle.main.resourceURL ?? Bundle.main.bundleURL).appending(path: "DebugFixtures/TestBook")
        }

        /// Imports the book and installs audio into its first two audio chapters.
        @MainActor
        @discardableResult
        static func importWithAudio(
            from directory: URL = bundledDirectory, into context: ModelContext, storage: BookStorage = BookStorage()
        ) async throws -> Folder {
            let epub = directory.appending(path: "TestBook.epub")
            guard FileManager.default.fileExists(atPath: epub.path) else { throw Failure.missingFixture(epub) }
            let outcome = try await BookImportService.importBook(from: epub, into: context, storage: storage)
            let folderID = outcome.folderID
            var descriptor = FetchDescriptor<Folder>(predicate: #Predicate { $0.id == folderID })
            descriptor.fetchLimit = 1
            guard let folder = try context.fetch(descriptor).first else { throw Failure.notImported }
            for name in ["one.m4a", "two.m4a"] { try await installAudio(named: name, in: folder, from: directory) }
            return folder
        }

        /// Installs the third audio set, into the chapter that had none: a session waiting there starts it.
        @MainActor
        static func installLastAudio(in folder: Folder, from directory: URL = bundledDirectory) async throws {
            try await installAudio(named: "three.m4a", in: folder, from: directory)
        }

        /// The most recently imported test book in the library, if there is one.
        @MainActor
        static func latest(in context: ModelContext) -> Folder? {
            let title = "Test Book With Audio"
            let descriptor = FetchDescriptor<Folder>(
                predicate: #Predicate { $0.name == title }, sortBy: [SortDescriptor(\.createdAt, order: .reverse)])
            return (try? context.fetch(descriptor))?.first
        }

        @MainActor
        static func installAudio(named name: String, in folder: Folder, from directory: URL) async throws {
            guard let chapter = chapters.first(where: { $0.audio == name }),
                let entry = folder.entries.first(where: { $0.title == chapter.title })
            else { throw Failure.notImported }
            let source = directory.appending(path: name)
            guard FileManager.default.fileExists(atPath: source.path) else { throw Failure.missingFixture(source) }
            let duration = try await AVURLAsset(url: source).load(.duration).seconds

            let fm = FileManager.default
            let staged = fm.temporaryDirectory.appending(path: "\(UUID().uuidString).m4a")
            try fm.copyItem(at: source, to: staged)
            let destination = fm.urls(for: .documentDirectory, in: .userDomainMask)[0]
                .appending(path: "\(UUID().uuidString).m4a")
            let projection = entry.projection
            let tokens = try JSONEncoder().encode(evenTimings(of: projection.text, duration: duration))
            guard let context = entry.modelContext else { throw Failure.notImported }
            try LibraryTransaction.run(in: context, changingAudioOf: [entry.id]) {
                try AudioLibrary.install(
                    staged, as: destination, in: entry, tokens: tokens, timingsIdentity: projection.identity,
                    hash: try FileHashing.sha256(url: staged), within: $0
                ) { $0.audioOrigin = .userFile(name: name) }
            }
        }

        /// One timing per word, each given an equal share of the audio.
        static func evenTimings(of text: String, duration: TimeInterval) -> [WordToken] {
            let ns = text as NSString
            var ranges: [NSRange] = []
            ns.enumerateSubstrings(in: NSRange(location: 0, length: ns.length), options: .byWords) { _, range, _, _ in
                ranges.append(range)
            }
            guard !ranges.isEmpty else { return [] }
            let share = duration / Double(ranges.count)
            return ranges.enumerated().map { index, range in
                WordToken(
                    word: ns.substring(with: range), nsRange: range, startTime: Double(index) * share,
                    endTime: Double(index + 1) * share)
            }
        }
    }
#endif
