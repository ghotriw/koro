import Foundation
import KoroLibrary
import SwiftData

/// Publishes this device's library in the sync folder: first the objects the folder lacks, then the manifest that names
/// them. Ending at any point leaves whole objects and the previous manifest; the next run goes on from there.
@MainActor
struct FolderPublisher {
    let folder: SyncFolder
    let context: ModelContext
    var books = BookStorage()
    /// What this device published last. What the library here has not taken of it stays published: no other manifest
    /// may name them.
    var previous: SyncManifest?
    /// As in `SyncFolder.publish`.
    var replacesDamaged = false
    var basis: SyncFolder.Basis?
    var putsAudio = true
    /// Objects this device needs and found damaged, for the others to put again.
    var damaged: Set<String> = []
    /// Objects the others found damaged: those named here are checked, and put again if they are.
    var suspects: Set<String> = []
    /// Told after each object put in the folder.
    var didPut: (_ done: Int, _ total: Int) -> Void = { _, _ in }

    struct Outcome: Equatable {
        /// The generation of the manifest in the folder now.
        var generation: UInt64
        /// Folders and entries left out: their contents here are not what their records say, so nobody could take them.
        /// A record that is not named changes nothing on the other devices.
        var omitted: Set<UUID> = []
        /// Every object the library here names, in the records left out too. Nil when a book's list cannot be read.
        var named: Set<String>? = []
    }

    struct LibraryUnreadable: LocalizedError {
        var errorDescription: String? { "The library could not be read, so nothing was published." }
    }

    func publish(as device: SyncDevice) async throws -> Outcome {
        for _ in 0..<5 {
            if let outcome = try await attempt(as: device, isLast: false) { return outcome }
        }
        // The library changes faster than it is published. What changed last goes with the next run.
        return try await attempt(as: device, isLast: true) ?? Outcome(generation: device.generation)
    }

    // MARK: - One attempt

    private struct Object {
        enum Content {
            case cover, book, document, body, tokens, audio
            case resource
        }

        let hash: String
        let content: Content
        /// The folder or the entry whose record names it.
        let owner: UUID
        /// Without it the record cannot be taken at all.
        var isRequired: Bool { content != .cover && content != .audio }
    }

    /// Nil when a record changed before its contents could be put in the folder: the manifest made for it is out of date.
    private func attempt(as device: SyncDevice, isLast: Bool) async throws -> Outcome? {
        // Only what is saved is published: other devices must not have changes this one could lose.
        try OwnSave.perform { try context.save() }
        guard var manifest = SyncManifest.build(from: context) else { throw LibraryUnreadable() }
        let library = manifest
        var omitted: Set<UUID> = []
        let named = objects(of: manifest, omitted: &omitted)
        // Every book here is checked for all of it, also one whose data is in the folder: iCloud brings files in any
        // order, and the device that put them may be gone.
        var resources: [UUID: [Object]] = [:]
        for object in named where object.content == .book {
            resources[object.owner] = try self.resources(of: object.owner)
            if resources[object.owner] == nil { omitted.insert(object.owner) }
        }
        let isWholeKnown = named.allSatisfy { $0.content != .book || resources[$0.owner] != nil }
        let entryObjects = manifest.entries.flatMap(\.objects)
        let all = named.flatMap { $0.content == .book ? (resources[$0.owner] ?? []) + [$0] : [$0] }
        let absent = try await folder.missingObjects(among: Set(all.map(\.hash)))
        let needed = all.filter {
            (putsAudio || $0.content != .audio) && (absent.contains($0.hash) || suspects.contains($0.hash))
        }

        var put: Set<String> = []
        func isInFolder(_ hash: String) -> Bool { !absent.contains(hash) || put.contains(hash) }
        for (index, object) in needed.enumerated() {
            try Task.checkCancellation()
            defer { didPut(index + 1, needed.count) }
            // A book's data goes last: it is not put for a book that is not whole.
            if object.content == .book, resources[object.owner]?.allSatisfy({ isInFolder($0.hash) }) != true {
                continue
            }
            // Records can share an object, and one of them can have it when another does not.
            if put.contains(object.hash) { continue }
            if try await self.put(object) {
                put.insert(object.hash)
            } else if !isLast, !isCurrent(object) {
                return nil
            } else {
                syncLog(.error, "FolderPublisher: no \(object.content) \(object.hash) of \(object.owner) here")
            }
        }
        for object in needed where object.isRequired && !isInFolder(object.hash) { omitted.insert(object.owner) }

        // A book is taken whole, so one without a chapter's document is not named.
        for entry in manifest.entries where entry.contentKind == .document && omitted.contains(entry.id) {
            if let book = entry.folderId { omitted.insert(book) }
        }
        manifest.folders.removeAll { omitted.contains($0.id) }
        manifest.entries.removeAll { omitted.contains($0.id) || $0.folderId.map(omitted.contains) == true }
        for index in manifest.entries.indices {
            manifest.entries[index].audioIsShared = manifest.entries[index].audioHash.map(isInFolder) ?? false
        }
        for index in manifest.folders.indices {
            manifest.folders[index].bookResources = resources[manifest.folders[index].id].map {
                Set($0.map(\.hash)).sorted()
            }
        }
        if let previous {
            let count = manifest.keep(previous, notTakenBy: library)
            if count > 0 {
                syncLog(
                    .warning, "FolderPublisher: \(count) changes published before are not taken yet — kept published")
            }
        }
        let generation = try await folder.publish(
            manifest, damagedObjects: damaged, libraryID: device.libraryID, deviceID: device.deviceID,
            deviceName: device.name,
            lastGeneration: device.generation, replacesDamaged: replacesDamaged, basis: basis)
        return Outcome(
            generation: generation, omitted: omitted,
            named: isWholeKnown ? Set(all.map(\.hash)).union(entryObjects) : nil)
    }

    /// What the records name, texts before audio, a book's data after its chapters.
    private func objects(of manifest: SyncManifest, omitted: inout Set<UUID>) -> [Object] {
        var texts: [Object] = []
        var audio: [Object] = []
        for entry in manifest.entries {
            let isDocument = entry.contentKind == .document
            guard let hash = isDocument ? entry.documentHash : entry.bodyHash else {
                omitted.insert(entry.id)
                continue
            }
            texts.append(Object(hash: hash, content: isDocument ? .document : .body, owner: entry.id))
            // Nothing is stored for no timings: every device knows the hash of no bytes.
            if let hash = entry.tokensHash, hash != FileHashing.emptyHash {
                texts.append(Object(hash: hash, content: .tokens, owner: entry.id))
            }
            if let hash = entry.audioHash { audio.append(Object(hash: hash, content: .audio, owner: entry.id)) }
        }
        for folder in manifest.folders {
            if let hash = folder.coverHash { texts.append(Object(hash: hash, content: .cover, owner: folder.id)) }
            if let hash = folder.bookDataHash { texts.append(Object(hash: hash, content: .book, owner: folder.id)) }
        }
        return texts + audio
    }

    /// Nil when the book's stored list cannot be read.
    private func resources(of book: UUID) throws -> [Object]? {
        guard let data = try fetchFolder(book)?.bookManifest?.resources else { return [] }
        let resources = try? JSONDecoder().decode([BookResourceRef].self, from: data)
        return resources?.map { Object(hash: $0.hash, content: .resource, owner: book) }
    }

    /// Returns false when this device does not have the contents the record names.
    private func put(_ object: Object) async throws -> Bool {
        let isSuspect = suspects.contains(object.hash)
        do {
            if let file = try file(of: object) {
                try await folder.putObject(object.hash, from: file, isSuspect: isSuspect)
            } else if let data = try data(of: object) {
                try await folder.putObject(object.hash, data: data, isSuspect: isSuspect)
            } else {
                return false
            }
            return true
        } catch SyncFolderError.damaged {
            return false
        } catch is DecodingError {
            // A book's stored data cannot be read. The other records are not to blame.
            return false
        } catch CocoaError.fileReadNoSuchFile, CocoaError.fileNoSuchFile {
            // The source went meanwhile, unless it is the sync folder that is gone.
            guard try await folder.library() != nil else { throw SyncFolderError.missing("library.json") }
            return false
        }
    }

    private func file(of object: Object) throws -> URL? {
        switch object.content {
        case .cover: try fetchFolder(object.owner).flatMap { CoverImageManager.shared.getURL(for: $0.coverImageName) }
        case .audio: try fetchEntry(object.owner).flatMap(AudioLibrary.existingFile)
        case .resource: books.file(named: object.hash, of: object.owner)
        case .book, .document, .body, .tokens: nil
        }
    }

    private func data(of object: Object) throws -> Data? {
        switch object.content {
        case .book: try fetchFolder(object.owner)?.bookDataPayload()?.encoded()
        case .document: try fetchEntry(object.owner)?.content?.document
        case .body: try fetchEntry(object.owner).map { Data($0.body.utf8) }
        case .tokens: try fetchEntry(object.owner)?.tokens
        case .cover, .audio, .resource: nil
        }
    }

    /// Whether the record still names the object.
    private func isCurrent(_ object: Object) -> Bool {
        switch object.content {
        case .cover, .book, .resource:
            guard let folder = try? fetchFolder(object.owner) else { return false }
            if object.content == .cover { return (folder.awaitedCoverHash ?? folder.coverHash) == object.hash }
            return object.content == .resource || folder.bookDataHash == object.hash
        case .document, .body, .tokens, .audio:
            guard let entry = try? fetchEntry(object.owner) else { return false }
            switch object.content {
            case .document: return entry.documentHash == object.hash
            case .body: return entry.bodyHash == object.hash
            case .tokens: return entry.tokensHash == object.hash
            default: return entry.audioHash == object.hash
            }
        }
    }

    private func fetchFolder(_ id: UUID) throws -> Folder? {
        try context.fetch(FetchDescriptor<Folder>(predicate: #Predicate { $0.id == id })).first
    }

    private func fetchEntry(_ id: UUID) throws -> Entry? {
        try context.fetch(FetchDescriptor<Entry>(predicate: #Predicate { $0.id == id })).first
    }
}
