import AVFoundation
import Foundation
import Observation
import SwiftData

/// The local queue of a book's chapters to generate or align (docs/books-speech.md, decisions 1 to 8, 14, 15, 21).
/// It keeps one `AudioJob` per chapter, hands each to `SpeechWork` to run, checks before every start that the job
/// is still needed and, before saving, that the chapter is as it was when the job started. Never synced.
@MainActor @Observable
final class AudioQueue {
    static let shared = AudioQueue()

    /// What the queue does with a chapter; replaced in tests.
    struct Hooks {
        /// Makes the speech for a chapter with the book's settings. Touches nothing in the library.
        var makeSpeech:
            (Entry, BookSpeechSettings, @escaping @MainActor (WorkProgress) -> Void) async throws ->
                TTSService.StagedSpeech
        /// Puts made speech in place as the chapter's audio.
        var installSpeech: (TTSService.StagedSpeech, Entry) throws -> Void
        /// Aligns a chapter with its chosen file and installs the result, inside the job's turn.
        var align: (AlignmentRun) async throws -> Void
        var modelVersion: (SpeechEngineKind) -> String

        /// What an alignment job hands the aligner.
        struct AlignmentRun {
            var entry: Entry
            var chosen: ChosenAudioFile
            /// The copy of the chosen file, which the job reads.
            var copy: URL
            var report: @MainActor (WorkProgress) -> Void
            /// Throws `ResultDiscarded` when the job or the chosen file changed. Called right before installing.
            var validate: () throws -> Void
        }

        @MainActor static var live: Hooks {
            Hooks(
                makeSpeech: { entry, settings, report in
                    try await TTSService.shared.makeAudio(
                        for: entry, voiceName: settings.voice, speed: settings.speed, report: report)
                },
                installSpeech: { staged, entry in try TTSService.shared.install(staged, in: entry) },
                align: { run in
                    guard let context = run.entry.modelContext else { throw ResultDiscarded() }
                    let service = AlignmentBookCreationService()
                    service.onProgress = run.report
                    _ = try await service.create(
                        audioURL: run.copy, markdown: run.entry.contentKind == .document ? "" : run.entry.body,
                        title: run.entry.title, target: .existing(run.entry), modelContext: context,
                        scheduling: .inSlot, displayName: run.chosen.originalName, beforeInstall: run.validate)
                },
                modelVersion: { $0.modelVersion })
        }
    }

    /// A result that no longer fits the chapter: nothing is saved, and the chapter is judged again.
    struct ResultDiscarded: Error {}

    struct MissingSettings: LocalizedError {
        var errorDescription: String? { "The book has no voice and speed to speak with." }
    }

    /// Why a result was thrown away; the job is looked at again.
    private enum Attempt {
        case notNeeded
        case generated(TTSService.StagedSpeech, AudioJobBasis)
        /// Made from the chosen file of this id.
        case aligned(UUID)
    }

    @ObservationIgnored var hooks: Hooks
    /// Where the copies of chosen files live. Replaced in tests.
    @ObservationIgnored var copiesDirectory = ChosenAudioFile.directory
    /// Copies of replaced choices that a running job may still read, removed once it ends.
    @ObservationIgnored private var retiredCopies: [UUID: [URL]] = [:]
    /// Called before the reads whose failure must not pass for "gone"; tests make it throw.
    @ObservationIgnored var willRead: (() throws -> Void)?
    let work: SpeechWork
    private(set) var context: ModelContext?

    /// The chapter the session waits at, which has *listen* priority.
    private(set) var listeningEntryID: UUID?

    @ObservationIgnored private var drivers: [UUID: (token: UUID, task: Task<Void, Never>)] = [:]
    @ObservationIgnored private var suspended = false

    init(work: SpeechWork = .shared, hooks: Hooks? = nil) {
        self.work = work
        self.hooks = hooks ?? .live
        work.onStatusChange = { [weak self] key, status in self?.mirror(key, status) }
    }

    // MARK: Lifecycle

    /// Opens the queue on a library. Call `resume()` to start the jobs.
    func configure(context: ModelContext) {
        self.context = context
    }

    /// On launch and when the app becomes active: a running job nobody runs becomes queued, jobs whose chapter is gone are
    /// dropped, and every queued or blocked job is started. Failed jobs wait for the user.
    func resume() {
        guard let context else { return }
        suspended = false
        for job in jobs() {
            // A chapter that cannot be read now is not gone: its job stays.
            if case .success(nil) = Result(catching: { try storedEntry(job.entryID) }) {
                context.delete(job)
                continue
            }
            // Only a job nobody runs is left over from a launch or a suspend: iOS also becomes active again
            // after Control Center or a system alert, with generation still running.
            if job.state == .running, drivers[job.entryID] == nil { job.state = .queued }
        }
        save()
        for job in jobs() where job.state != .failed { startDriver(job.entryID) }
    }

    /// In the background on iOS (decision 15): the running job is cancelled and queued again, and nothing runs
    /// until `resume()`.
    func suspend() {
        suspended = true
        for (entryID, driver) in drivers {
            driver.task.cancel()
            // Frees the chapter's key at once: `resume()` may come before the cancelled work has unwound.
            work.cancel(entryID)
        }
        drivers.removeAll()
        for job in jobs() where job.state == .running || job.state == .blocked { job.state = .queued }
        save()
    }

    /// Stops everything and lets go of the library, before it is erased.
    func shutDown() {
        suspend()
        context = nil
        listeningEntryID = nil
    }

    // MARK: Reading

    func job(for entryID: UUID) -> AudioJob? { jobs(of: entryID).first }

    func jobs() -> [AudioJob] {
        guard let context else { return [] }
        return (try? context.fetch(FetchDescriptor<AudioJob>())) ?? []
    }

    private func jobs(of entryID: UUID) -> [AudioJob] {
        guard let context else { return [] }
        return (try? context.fetch(FetchDescriptor<AudioJob>(predicate: #Predicate { $0.entryID == entryID }))) ?? []
    }

    // MARK: Queueing

    /// Queues a job for `entry`, or raises the one it has: a chapter never gets a second job. Returns nil when
    /// the chapter does not need one (the check of decision 8 applied now) or there is no library.
    /// An existing job that is still needed keeps its intent, and a failed one is queued again. One that is not, such
    /// as a failed alignment of a chapter whose source is the book again, gives way to a new job unless it runs.
    @discardableResult
    func enqueue(
        _ entry: Entry, intent: AudioJobIntent, priority: SpeechPriority
    ) -> AudioJob? {
        guard let context else { return nil }
        let chosenFile = chosenFile(for: entry.id)
        var priority = priority
        if let existing = job(for: entry.id) {
            if existing.state == .running
                || existing.isStillNeeded(
                    entry: entry, settings: entry.folder?.speechSettings, chosen: chosenFile,
                    modelVersion: hooks.modelVersion)
            {
                raise(existing, to: priority)
                if existing.state == .failed { retry(entry.id) }
                return existing
            }
            priority = max(priority, existing.priority)
            cancel(entry.id)
        }
        let chosen = intent == .align ? chosenFile : nil
        let new = AudioJob(
            entry: entry, intent: intent, priority: priority, chosenFileID: chosen?.fileID)
        guard
            new.isStillNeeded(
                entry: entry, settings: entry.folder?.speechSettings, chosen: chosen, modelVersion: hooks.modelVersion)
        else { return nil }
        context.insert(new)
        save()
        startDriver(entry.id)
        return new
    }

    /// Raises a job’s priority without lowering an existing request.
    func raise(_ job: AudioJob, to priority: SpeechPriority) {
        if priority > job.priority { setPriority(priority, of: job) }
        save()
    }

    /// Queues a failed job again. The user's action: only it retries.
    func retry(_ entryID: UUID) {
        guard let job = job(for: entryID), job.state == .failed else { return }
        job.state = .queued
        job.message = nil
        job.revision += 1
        save()
        startDriver(entryID)
    }

    /// The chapter changes in `transaction` in a way a result of the job in progress would not fit (a chosen file, the
    /// source): its revision rises, so that result is discarded, and a running job starts over.
    func invalidate(_ entryID: UUID, within transaction: LibraryTransaction) {
        guard let job = job(for: entryID) else { return }
        job.revision += 1
        if job.state == .running { transaction.afterStoring { [work] in work.cancel(entryID) } }
    }

    /// The chapter's source changes in `transaction`. A job that runs starts over and is dropped by the check before it
    /// starts, if it is not needed. One that waits or failed is removed now if `isObsolete`: nothing would start a failed
    /// job again, and its error would stand in the way of the new source.
    func endJob(
        of entryID: UUID, within transaction: LibraryTransaction, if isObsolete: (AudioJob) -> Bool = { _ in true }
    ) {
        guard let job = job(for: entryID), job.state != .running, isObsolete(job) else {
            return invalidate(entryID, within: transaction)
        }
        context?.delete(job)
        transaction.afterStoring { [self] in stop(entryID) }
    }

    /// Removes the chapter's job, stopping it if it runs. Its result, if one arrives, is discarded.
    func cancel(_ entryID: UUID) {
        guard let job = job(for: entryID) else { return }
        context?.delete(job)
        save()
        stop(entryID)
    }

    /// Ends the work of a job that is gone.
    private func stop(_ entryID: UUID) {
        work.cancel(entryID)
        drivers[entryID]?.task.cancel()
        drivers[entryID] = nil
        flushRetiredCopies(of: entryID)
    }

    /// Stops the work for a deleted chapter. Called by `DeletionService`.
    static func stopWork(entryID: UUID) {
        shared.drivers[entryID]?.task.cancel()
        shared.drivers[entryID] = nil
        shared.work.cancel(entryID)
    }

    /// Deletes a chapter's job and chosen file in the context only. Returns the copies of the chosen files, to be removed
    /// once that is saved.
    static func deleteRecords(entryID: UUID, in context: ModelContext) -> [URL] {
        for job in (try? context.fetch(FetchDescriptor<AudioJob>(predicate: #Predicate { $0.entryID == entryID })))
            ?? []
        {
            context.delete(job)
        }
        var copies: [URL] = []
        for file
            in (try? context.fetch(FetchDescriptor<ChosenAudioFile>(predicate: #Predicate { $0.entryID == entryID })))
            ?? []
        {
            copies.append(file.copyURL(in: shared.copiesDirectory))
            context.delete(file)
        }
        return copies
    }

    /// Only the alignment the session waits for takes priority over batch jobs.
    func setListening(_ entryID: UUID?) {
        listeningEntryID = entryID
        // At most one book job has *listen*: any other that has it is one the session left, even one it left
        // before this queue was told it waited there.
        for left in jobs() where left.priority == .listen && left.entryID != entryID {
            setPriority(.batch, of: left)
        }
        if let entryID, let waiting = job(for: entryID) { raise(waiting, to: .listen) }
        save()
    }

    private func setPriority(_ priority: SpeechPriority, of job: AudioJob) {
        job.priority = priority
        work.setPriority(priority, for: job.entryID)
    }

    // MARK: Running

    private func startDriver(_ entryID: UUID) {
        guard !suspended, context != nil, drivers[entryID] == nil else { return }
        let token = UUID()
        let task = Task { @MainActor [weak self] in
            await self?.drive(entryID)
            if self?.drivers[entryID]?.token == token { self?.drivers[entryID] = nil }
        }
        drivers[entryID] = (token, task)
    }

    private func drive(_ entryID: UUID) async {
        defer { flushRetiredCopies(of: entryID) }
        while !Task.isCancelled {
            // The run that read a replaced copy has ended.
            flushRetiredCopies(of: entryID)
            guard let job = job(for: entryID), job.state != .failed else { return }
            let token = job.token
            let request: SpeechWork.Request
            do {
                guard let entry = try storedEntry(entryID) else {
                    context?.delete(job)
                    save()
                    return
                }
                request = try makeRequest(for: job, entry: entry)
            } catch {
                fail(job, error)
                return
            }
            do {
                let attempt = try await work.run(request) { [self] report in
                    try await self.attempt(entryID, token: token, report: report)
                }
                // The job this run was for may be gone, or replaced by a newer one for the same chapter.
                let current = self.job(for: entryID)
                switch attempt {
                case .notNeeded:
                    if let current, current.token == token { context?.delete(current) }
                    save()
                    return
                case .aligned(let fileID):
                    if current?.token == token { finish(entryID, deletingChosenFile: fileID) }
                    return
                case .generated(let staged, let basis):
                    let entry: Entry?
                    do {
                        entry = try storedEntry(entryID)
                    } catch {
                        staged.discard()
                        throw error
                    }
                    guard let entry, let job = current, job.token == token else {
                        staged.discard()
                        return
                    }
                    if resultFits(staged, basis: basis, entry: entry, job: job) {
                        do {
                            try hooks.installSpeech(staged, entry)
                            finish(entryID)
                        } catch {
                            staged.discard()
                            fail(job, error)
                        }
                        return
                    }
                    // The chapter changed meanwhile: nothing is saved, and the chapter is judged again.
                    staged.discard()
                    job.state = .queued
                    save()
                }
            } catch is ResultDiscarded {
                // The chapter, its file or its job changed while the work ran: judged again.
                if let job = self.job(for: entryID), job.token == token { job.state = .queued }
                save()
            } catch is CancellationError {
                // Cancelled by the user: the job is gone. Suspended: the whole driver is cancelled. Otherwise
                // the job was invalidated, and it starts over.
                if Task.isCancelled || self.job(for: entryID) == nil { return }
            } catch {
                // As above: the error may be of a run whose job was cancelled and queued again since.
                guard let job = self.job(for: entryID) else { return }
                if job.token == token {
                    fail(job, error)
                    return
                }
            }
        }
    }

    private func makeRequest(for job: AudioJob, entry: Entry) throws -> SpeechWork.Request {
        guard job.intent.isGeneration else {
            let copy = chosenFile(for: entry.id)?.copyURL(in: copiesDirectory)
            var space: (@Sendable () async throws -> Int64)?
            if let copy {
                space = { @Sendable in
                    let duration = (try? await AVURLAsset(url: copy).load(.duration).seconds) ?? 0
                    let size = (try? FileManager.default.attributesOfItem(atPath: copy.path)[.size] as? Int64) ?? 0
                    return SpeechSpace.alignment(duration: duration.isFinite ? duration : 0, fileSize: size)
                }
            }
            return SpeechWork.Request(
                key: entry.id, kind: .align, priority: job.priority, order: job.chapterOrder, spaceNeeded: space)
        }
        guard let settings = entry.folder?.speechSettings else { throw MissingSettings() }
        let characters = entry.renderedTextLength ?? 0
        let charactersPerSecond = SpeechSpace.charactersPerSecond(in: context)
        return SpeechWork.Request(
            key: entry.id, kind: .generate, priority: job.priority, order: job.chapterOrder,
            engine: settings.engine,
            spaceNeeded: {
                SpeechSpace.generation(
                    duration: SpeechSpace.estimatedDuration(
                        characters: characters, speed: settings.speed, charactersPerSecond: charactersPerSecond))
            })
    }

    /// Runs in the job's turn, every time it starts: checks that it is still needed (decision 8), records what
    /// the chapter is now (decision 14) and makes the result.
    private func attempt(
        _ entryID: UUID, token: UUID, report: @escaping @MainActor (WorkProgress) -> Void
    ) async throws -> Attempt {
        // A failed read fails the job: taken for "not needed", it would delete it.
        let jobs = try read(FetchDescriptor<AudioJob>(predicate: #Predicate { $0.entryID == entryID }))
        guard let job = jobs.first, job.token == token else { return .notNeeded }
        let entry = try storedEntry(entryID)
        let chosen =
            job.intent == .align
            ? try read(FetchDescriptor<ChosenAudioFile>(predicate: #Predicate { $0.entryID == entryID })).first : nil
        guard
            job.isStillNeeded(
                entry: entry, settings: entry?.folder?.speechSettings, chosen: chosen, modelVersion: hooks.modelVersion),
            let entry
        else { return .notNeeded }
        let basis = AudioJobBasis(entry: entry, job: job)
        if job.intent == .align, let chosen {
            let validate: () throws -> Void = { [self] in
                guard let current = self.job(for: entryID), current.token == token,
                    current.revision == basis.revision, chosenFile(for: entryID)?.fileID == basis.chosenFileID,
                    entry.audioSource == .userFile
                else { throw ResultDiscarded() }
            }
            // Read now: another choice deletes this record.
            let fileID = chosen.fileID
            try await hooks.align(
                Hooks.AlignmentRun(
                    entry: entry, chosen: chosen, copy: chosen.copyURL(in: copiesDirectory), report: report,
                    validate: validate))
            return .aligned(fileID)
        }
        guard let settings = entry.folder?.speechSettings else { throw MissingSettings() }
        let staged = try await hooks.makeSpeech(entry, settings, report)
        return .generated(staged, basis)
    }

    /// Whether a result may be saved: the chapter's text, audio, source, revision and chosen file are as they were,
    /// and the speech was made for the settings the book has now.
    private func resultFits(_ staged: TTSService.StagedSpeech, basis: AudioJobBasis, entry: Entry, job: AudioJob)
        -> Bool
    {
        guard !entry.isDeleted, AudioJobBasis(entry: entry, job: job) == basis,
            let settings = entry.folder?.speechSettings
        else { return false }
        let expected = SpeechInput.hash(
            textIdentity: entry.textIdentity, voice: settings.voice, speed: settings.speed,
            modelVersion: hooks.modelVersion(settings.engine))
        return staged.origin.generated?.speechInputHash == expected
    }

    /// Removes the finished job and the file it aligned. A file chosen since then stays, for the next "Align".
    private func finish(_ entryID: UUID, deletingChosenFile fileID: UUID? = nil) {
        if let job = job(for: entryID) { context?.delete(job) }
        if let chosen = chosenFile(for: entryID), chosen.fileID == fileID {
            let copy = chosen.copyURL(in: copiesDirectory)
            context?.delete(chosen)
            // Unsaved, the store still names the copy. One that stays is swept at launch.
            if (try? context?.save()) != nil { try? FileManager.default.removeItem(at: copy) }
        } else {
            save()
        }
    }

    private func fail(_ job: AudioJob, _ error: Error) {
        job.state = .failed
        job.message = error.localizedDescription
        save()
    }

    /// Mirrors what `SpeechWork` does with a request into its job.
    private func mirror(_ key: UUID, _ status: SpeechWork.Status) {
        guard let job = job(for: key), job.state != .failed else { return }
        switch status {
        case .waiting: job.state = .queued
        case .running: job.state = .running
        case .blocked(let reason):
            job.state = .blocked
            job.message = reason
            return
        }
        job.message = nil
    }

    // MARK: Chosen files

    /// Chooses `url` as the audio of `chapter` (decisions 12 and 13): checks the space, copies the file into
    /// the queue's folder under a new file id, replaces the chapter's earlier choice and makes the chapter's
    /// source a user file. No job is queued: that is "Align". The caller holds access to `url`.
    /// - Throws: `SpeechWork.Failure.notEnoughSpace` when the copy would not fit, the errors of the copy and the save, and
    ///   `ResultDiscarded` when the chapter was deleted meanwhile.
    @discardableResult
    func chooseFile(
        for chapter: Entry, from url: URL, name: String? = nil, save: (ModelContext) throws -> Void = { try $0.save() }
    ) async throws -> ChosenAudioFile {
        guard let context else { throw ResultDiscarded() }
        let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int64) ?? 0
        let needed = SpeechSpace.copy(fileSize: size)
        let available = work.availableSpace()
        guard available >= needed else { throw SpeechWork.Failure.notEnoughSpace(needed: needed, available: available) }

        let chapterID = chapter.id
        let record = ChosenAudioFile(
            entryID: chapterID, originalName: name ?? url.lastPathComponent,
            fileExtension: url.pathExtension.isEmpty ? "audio" : url.pathExtension.lowercased())
        let directory = copiesDirectory
        let destination = record.copyURL(in: directory)
        try await Task.detached(priority: .userInitiated) {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            do {
                try FileManager.default.copyItem(at: url, to: destination)
            } catch {
                try? FileManager.default.removeItem(at: destination)
                throw error
            }
        }.value

        // The chapter may have been deleted during the copy, and a deleted model must not be touched.
        guard let chapter = entry(chapterID), !chapter.isDeleted else {
            try? FileManager.default.removeItem(at: destination)
            throw ResultDiscarded()
        }
        let earlier = chosenFile(for: chapter.id)
        let earlierCopy = earlier?.copyURL(in: directory)
        do {
            try LibraryTransaction.run(in: context, save: save) { transaction in
                if let earlier { context.delete(earlier) }
                context.insert(record)
                chapter.setAudioSource(.userFile)
                // Neither speech nor an alignment with the earlier file is wanted: the user presses Align again.
                endJob(of: chapterID, within: transaction)
            }
        } catch {
            try? FileManager.default.removeItem(at: destination)
            throw error
        }
        if let earlierCopy { retireCopy(earlierCopy, of: chapter.id) }
        return record
    }

    /// "Align": queues, as *batch* jobs of the user, every chapter among `chapters` that has a file chosen on this
    /// device and a user file as its source.
    @discardableResult
    func queueAlignment(of chapters: [Entry]) -> QueueResult {
        var result = QueueResult()
        for chapter in chapters where chapter.audioSource == .userFile && chosenFile(for: chapter.id) != nil {
            let had = job(for: chapter.id) != nil
            guard enqueue(chapter, intent: .align, priority: .batch) != nil else { continue }
            if had { result.alreadyQueued += 1 } else { result.queued += 1 }
        }
        return result
    }

    /// A replaced copy goes now, or when the job that may be reading it ends.
    private func retireCopy(_ url: URL, of entryID: UUID) {
        if job(for: entryID)?.state == .running {
            retiredCopies[entryID, default: []].append(url)
        } else {
            try? FileManager.default.removeItem(at: url)
        }
    }

    private func flushRetiredCopies(of entryID: UUID) {
        guard job(for: entryID)?.state != .running else { return }
        for url in retiredCopies.removeValue(forKey: entryID) ?? [] { try? FileManager.default.removeItem(at: url) }
    }

    /// At launch: copies no choice names, left by a crash or a kill, are removed. Never while a job runs, and nothing is
    /// removed when the choices cannot be read.
    func sweepOrphanedCopies() {
        guard drivers.isEmpty, context != nil, let chosen = try? read(FetchDescriptor<ChosenAudioFile>()) else {
            return
        }
        let names = Set(chosen.map { $0.copyURL(in: copiesDirectory).lastPathComponent })
        let files =
            (try? FileManager.default.contentsOfDirectory(at: copiesDirectory, includingPropertiesForKeys: nil)) ?? []
        for file in files where !names.contains(file.lastPathComponent) {
            try? FileManager.default.removeItem(at: file)
        }
    }

    // MARK: Lookups

    private func read<T>(_ descriptor: FetchDescriptor<T>) throws -> [T] {
        guard let context else { return [] }
        try willRead?()
        return try context.fetch(descriptor)
    }

    /// Nil only when there is no such entry.
    private func storedEntry(_ id: UUID) throws -> Entry? {
        try read(FetchDescriptor<Entry>(predicate: #Predicate { $0.id == id })).first
    }

    private func entry(_ id: UUID) -> Entry? {
        guard let context else { return nil }
        return try? context.fetch(FetchDescriptor<Entry>(predicate: #Predicate { $0.id == id })).first
    }

    func chosenFile(for entryID: UUID) -> ChosenAudioFile? {
        guard let context else { return nil }
        return try? context.fetch(FetchDescriptor<ChosenAudioFile>(predicate: #Predicate { $0.entryID == entryID }))
            .first
    }

    private func save() { try? context?.save() }
}
